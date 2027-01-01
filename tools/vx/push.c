// SPDX-License-Identifier: BSD-2-Clause
// `vx push NODE [NAME=]FILE...`, `vx run NODE PROGRAM [manifest=FILE] [ARG...]`
// and `vx warmboot NODE [kernel=FILE bootfs=FILE [cmdline=FILE]]` (M05-2,
// M05-4). Before a byte is sent the files' build stamp is compared with each
// other and with the node's (remote loop R10): a set that does not match is not
// pushed. The node checks the same again.
//
// For tests of the node's refusals alone: VX_PUSH_STAMP=S sends S as the stamp
// and skips the host's check of it; VX_PUSH_CORRUPT=1 alters a byte after the
// hashes were taken.
#include <errno.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <bootimg/bootimg.h>
#include <gateconn/gateconn.h>
#include <pushwire/pushwire.h>
#include <sha256/sha256.h>

#include "ops.h"
#include "push.h"
#include "remote.h"
#include "vx.h"

#define CHUNK 16384u
#define ATTEMPT (GC_SECOND * 3 / 4) // of a poll while the node boots
#define BOOT_WAIT (90 * GC_SECOND)  // for it to come back

static const char usage[] = "usage: vx push NODE [NAME=]FILE...\n"
                            "       vx run NODE PROGRAM [manifest=FILE] [ARG...]\n"
                            "       vx warmboot NODE [kernel=FILE bootfs=FILE [cmdline=FILE]]";

static uint64_t now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * GC_SECOND + (uint64_t)t.tv_nsec;
}

struct node {
    const char *name;
    char *address;
    uint8_t key[NOISE_KEY];
};

struct file {
    struct push_item item;
    uint8_t *data;
};

// One connection and what came of it.
struct exchange {
    const char *const *words;
    unsigned count;
    enum gc_op op;
    const struct file *file; // for push: what is sent after the reply
    unsigned files;
    uint64_t limit; // of the whole; 0: none
    char *text;     // when set, data goes here (cut at size) and not to stdout
    size_t size, length;
    uint32_t reply, code;
    uint64_t sent_at; // when the first data left
    const char *trouble;
    char said[160]; // the reply's text
};

static int dial(const char *address)
{
    const char *colon = strrchr(address, ':');
    const char *close_at = address[0] == '[' ? strchr(address, ']') : nullptr;
    if (close_at)
        colon = close_at[1] == ':' ? close_at + 1 : nullptr;
    else if (colon && strchr(address, ':') != colon)
        colon = nullptr;
    char *host = close_at ? fmt("%.*s", (int)(close_at - address - 1), address + 1)
                 : colon  ? fmt("%.*s", (int)(colon - address), address)
                          : fmt("%s", address);
    char *port = colon ? fmt("%s", colon + 1) : fmt("%u", GW_PORT);
    struct addrinfo hints = {.ai_socktype = SOCK_STREAM}, *found;
    if (getaddrinfo(host, port, &hints, &found))
        return -1;
    int fd = -1;
    for (struct addrinfo *a = found; a && fd < 0; a = a->ai_next) {
        fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd >= 0 && connect(fd, a->ai_addr, a->ai_addrlen)) {
            close(fd);
            fd = -1;
        }
    }
    freeaddrinfo(found);
    return fd;
}

static bool send_all(int fd, const uint8_t *p, size_t n)
{
    while (n) {
        ssize_t k = write(fd, p, n);
        if (k < 0 && errno == EINTR)
            continue;
        if (k <= 0)
            return false;
        p += k;
        n -= (size_t)k;
    }
    return true;
}

static bool send_files(int fd, struct gc *c, struct exchange *x)
{
    static uint8_t out[GW_PREFIX + 1 + CHUNK + CRYPTO_TAG];
    x->sent_at = now();
    uint64_t total = 0, sent = 0;
    for (unsigned i = 0; i < x->files; i++)
        total += x->file[i].item.size;
    bool paused = false;
    for (unsigned i = 0; i < x->files; i++) {
        const struct file *f = &x->file[i];
        for (uint64_t at = 0; at < f->item.size; at += CHUNK) {
            size_t n = f->item.size - at < CHUNK ? (size_t)(f->item.size - at) : CHUNK;
            size_t k = gc_send(c, GW_DATA, f->data + at, n, out, sizeof out, now());
            if (!k || !send_all(fd, out, k))
                return false;
            sent += n;
            if (!paused && sent * 2 >= total) {
                paused = true;
                remote_pause();
            }
        }
    }
    size_t k = gc_send(c, GW_END, nullptr, 0, out, sizeof out, now());
    return k && send_all(fd, out, k);
}

// False: the connection failed, and x->trouble says how.
static bool converse(int fd, const struct node *node, struct exchange *x)
{
    static struct gc c;
    static uint8_t in[GW_FRAME_MAX], got[65536];
    uint8_t key[NOISE_KEY], ephemeral[NOISE_KEY], out[GW_PREFIX + 1 + GW_REQUEST_MAX + CRYPTO_TAG];
    uint8_t body[GW_REQUEST_MAX];
    size_t body_length = gw_request_build(body, sizeof body, x->words, x->count);
    if (!body_length)
        die("the request is too long");
    remote_key(key);
    remote_random(ephemeral, sizeof ephemeral);
    gc_host(&c, in, sizeof in, key, node->key, ephemeral, out, now());
    crypto_wipe(key, sizeof key);
    // For the test of R12 alone: once in this process, a first message the node
    // cannot take, as a client of a changed wire would send.
    static bool spoiled;
    if (getenv("VX_TEST_OLD_BASE") && !spoiled) {
        spoiled = true;
        out[GW_PREFIX + NOISE_MESSAGE1 - 1] ^= 1;
    }
    crypto_wipe(ephemeral, sizeof ephemeral);
    uint64_t end = x->limit ? now() + x->limit : GC_NEVER;
    x->trouble = "the connection broke";
    if (!send_all(fd, out, GW_PREFIX + NOISE_MESSAGE1))
        return false;
    bool replied = false;
    // Data and an exit status follow the reply of these.
    bool more = x->op == GC_OP_STATUS || x->op == GC_OP_PUSH || x->op == GC_OP_RUN;
    for (;;) {
        uint64_t t = now(), at = gc_deadline(&c);
        at = end < at ? end : at;
        int wait = at == GC_NEVER ? -1 : at <= t ? 0 : (int)((at - t) / 1000000 + 1);
        struct pollfd p = {.fd = fd, .events = POLLIN};
        int ready = poll(&p, 1, wait);
        if (ready < 0 && errno != EINTR)
            die("poll: %s", strerror(errno));
        if (now() >= end) {
            x->trouble = "no answer in time";
            return false;
        }
        const char *why = gc_expired(&c, now());
        if (why) {
            x->trouble = why;
            return false;
        }
        size_t n = gc_control(&c, out, sizeof out, now());
        if (n && !send_all(fd, out, n))
            return false;
        if (ready <= 0)
            continue;
        ssize_t r = read(fd, got, sizeof got);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0) {
            x->trouble = replied ? "closed before the end"
                                 : "closed with no reply: is this key in the node's trust list?";
            return false;
        }
        const uint8_t *data = got;
        size_t left = (size_t)r;
        for (;;) {
            struct gc_item item;
            enum gc_event e = gc_input(&c, &data, &left, &item);
            if (e == GC_MORE)
                break;
            switch (e) {
            case GC_OPEN:
                n = gc_send(&c, GW_REQUEST, body, body_length, out, sizeof out, now());
                if (!send_all(fd, out, n))
                    return false;
                break;
            case GC_REPLY:
                replied = true;
                x->reply = item.status;
                snprintf(x->said, sizeof x->said, "%.*s", (int)item.length, item.data);
                if (item.length && (item.status || !x->text))
                    fprintf(item.status ? stderr : stdout, "%.*s%s", (int)item.length, item.data,
                            item.data[item.length - 1] == '\n' ? "" : "\n");
                if (item.status || !more)
                    return true;
                if (x->op == GC_OP_PUSH && !send_files(fd, &c, x))
                    return false;
                break;
            case GC_DATA:
                if (x->text) {
                    size_t room = x->size - 1 - x->length;
                    size_t k = item.length < room ? item.length : room;
                    memcpy(x->text + x->length, item.data, k);
                    x->length += k;
                    x->text[x->length] = '\0';
                } else {
                    fwrite(item.data, 1, item.length, stdout);
                    fflush(stdout);
                }
                break;
            case GC_END:
                if (x->op == GC_OP_STATUS)
                    return true;
                break;
            case GC_EXIT:
                x->code = item.status;
                return true;
            default:
                x->trouble = item.why ? item.why : "a record out of place";
                return false;
            }
        }
    }
}

// False: it could not be had, and x->trouble says how.
static bool try_exchange(const struct node *node, struct exchange *x)
{
    int fd = dial(node->address);
    if (fd < 0) {
        x->trouble = "cannot connect";
        return false;
    }
    bool ok = converse(fd, node, x);
    close(fd);
    return ok;
}

// An exchange that has to work: the reply's status is all that may say no.
static int exchange(const struct node *node, struct exchange *x)
{
    if (!try_exchange(node, x))
        die("%s: %s", node->name, x->trouble);
    return x->reply ? 1 : 0;
}

// ---- status ----

struct status {
    char build[17], abi[17];
    long warm; // -1: not said yet
};

static bool read_status(const struct node *node, struct status *s, uint64_t limit)
{
    static char text[8192];
    static const char *const words[] = {"status"};
    struct exchange x = {.words = words,
                         .count = 1,
                         .op = GC_OP_STATUS,
                         .limit = limit,
                         .text = text,
                         .size = sizeof text};
    *s = (struct status){.warm = -1};
    if (!try_exchange(node, &x) || x.reply)
        return false;
    // build= is what commit names; abi= what pushed images are checked against.
    const char *build = strstr(text, "build="), *abi = strstr(text, "\nabi="),
               *warm = strstr(text, "\nwarm ");
    if (!build || strlen(build) < 6 + 16 || !abi || strlen(abi) < 5 + 16)
        return false;
    memcpy(s->build, build + 6, 16);
    memcpy(s->abi, abi + 5, 16);
    if (warm)
        s->warm = strtol(warm + 6, nullptr, 10);
    return true;
}

static struct node find(const char *name)
{
    struct node node = {.name = name};
    remote_find(name, &node.address, node.key);
    signal(SIGPIPE, SIG_IGN);
    return node;
}

enum node_answer push_status(const char *name, char *out, size_t cap, uint64_t limit)
{
    struct node node = find(name);
    static const char *const words[] = {"status"};
    struct exchange x = {
        .words = words, .count = 1, .op = GC_OP_STATUS, .limit = limit, .text = out, .size = cap};
    out[0] = '\0';
    if (try_exchange(&node, &x) && !x.reply)
        return NODE_OK_ANSWER;
    return !strcmp(x.trouble, "cannot connect") ? NODE_DOWN : NODE_WILL_NOT_TALK;
}

int push_request(const char *name, const char *const *words, unsigned count, char *reply,
                 size_t cap)
{
    struct node node = find(name);
    struct gw_request request = {.count = count};
    for (unsigned i = 0; i < count; i++)
        request.word[i] = words[i];
    struct exchange x = {.words = words, .count = count};
    if (!gc_op_parse(&request, &x.op))
        die("'%s' is not an operation", words[0]);
    int status = exchange(&node, &x);
    if (reply && cap)
        snprintf(reply, cap, "%s", x.said);
    return status;
}

// ---- files ----

static struct file load_file(const char *name, const char *path)
{
    struct file f = {};
    size_t n = 0;
    f.data = (uint8_t *)read_file(path, &n);
    if (!f.data)
        die("cannot read %s", path);
    if (!n)
        die("%s is empty", path);
    if (strlen(name) >= sizeof f.item.name || push_kind_of(name) == PUSH_BAD)
        die("'%s' is not a name that can be pushed", name);
    memcpy(f.item.name, name, strlen(name) + 1);
    f.item.size = n;
    struct sha256 hash;
    sha256_init(&hash);
    sha256_update(&hash, f.data, n);
    sha256_final(&hash, f.item.sha256);
    return f;
}

static const char *base_name(const char *path)
{
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

// "NAME=FILE", or a file that goes to bin/ under its own name.
static struct file argument(const char *word)
{
    const char *equals = strchr(word, '=');
    if (equals) {
        char *name = fmt("%.*s", (int)(equals - word), word);
        if (push_kind_of(name) != PUSH_BAD)
            return load_file(name, equals + 1);
    }
    return load_file(fmt("bin/%s", base_name(word)), word);
}

// A kernel or a boot image for a warm boot owes the faults first (R11).
static void warm_faults(const struct node *node, const struct file *file, unsigned files)
{
    struct remote_file kernel = {}, bootfs = {};
    for (unsigned i = 0; i < files; i++) {
        if (!strcmp(file[i].item.name, "warm/kernel"))
            kernel = (struct remote_file){"kernel", file[i].data, file[i].item.size};
        if (!strcmp(file[i].item.name, "warm/bootfs"))
            bootfs = (struct remote_file){"bootfs", file[i].data, file[i].item.size};
    }
    faults_gate(node->name, kernel.data ? &kernel : nullptr, bootfs.data ? &bootfs : nullptr);
}

// 0, or the exit status of a push the node refused.
static int push_files(const struct node *node, struct file *file, unsigned files)
{
    warm_faults(node, file, files);
    struct status s;
    if (!read_status(node, &s, 0))
        die("%s: no status", node->name);
    const char *forced = getenv("VX_PUSH_STAMP");
    uint64_t total = 0;
    for (unsigned i = 0; i < files; i++) {
        enum push_kind kind = push_kind_of(file[i].item.name);
        char stamp[17];
        if ((kind == PUSH_BIN || kind == PUSH_LIB) && !forced) {
            if (!push_stamp_find(file[i].data, file[i].item.size, stamp))
                die("%s: no build stamp: not an image of a VectraOS build", file[i].item.name);
            if (strcmp(stamp, s.abi))
                die("%s is of build %s and %s runs %s: nothing was pushed", file[i].item.name,
                    stamp, node->name, s.abi);
        }
        total += file[i].item.size;
    }
    if (getenv("VX_PUSH_CORRUPT"))
        file[0].data[file[0].item.size / 2] ^= 1;
    static char words_text[PUSH_ITEMS_MAX][PUSH_NAME_MAX + 96];
    static const char *words[GW_WORDS_MAX];
    words[0] = "push";
    words[1] = fmt("stamp=%s", forced ? forced : s.abi);
    for (unsigned i = 0; i < files; i++) {
        if (!push_item_format(&file[i].item, words_text[i], sizeof words_text[i]))
            die("a name is too long");
        words[2 + i] = words_text[i];
    }
    struct exchange x = {
        .words = words, .count = 2 + files, .op = GC_OP_PUSH, .file = file, .files = files};
    if (exchange(node, &x))
        return 1;
    if (x.code) // what was sent is not taken
        return 1;
    double seconds = (double)(now() - x.sent_at) / 1e9;
    printf("vx: pushed %llu bytes in %.3f s, %.2f MB/s\n", (unsigned long long)total, seconds,
           (double)total / 1e6 / seconds);
    fflush(stdout);
    return 0;
}

static int push_operation(const struct node *node, int argc, char **argv)
{
    static struct file file[PUSH_ITEMS_MAX];
    if (argc < 1 || argc > PUSH_ITEMS_MAX)
        die("%s", usage);
    for (int i = 0; i < argc; i++)
        file[i] = argument(argv[i]);
    return push_files(node, file, (unsigned)argc);
}

// A file is pushed and then run; anything else names what was pushed before.
static int run_operation(const struct node *node, int argc, char **argv)
{
    if (argc < 1)
        die("%s", usage);
    const char *program = base_name(argv[0]);
    int at = 1;
    struct stat info;
    if (!stat(argv[0], &info) && S_ISREG(info.st_mode)) {
        static struct file file[2];
        unsigned files = 1;
        file[0] = load_file(fmt("bin/%s", program), argv[0]);
        if (at < argc && !strncmp(argv[at], "manifest=", 9))
            file[files++] = load_file(fmt("manifests/%s", program), argv[at++] + 9);
        int status = push_files(node, file, files);
        if (status)
            return status;
    }
    static const char *words[GW_WORDS_MAX];
    if (argc - at > GW_WORDS_MAX - 2)
        die("too many arguments");
    words[0] = "run";
    words[1] = program;
    unsigned count = 2;
    for (; at < argc; at++)
        words[count++] = argv[at];
    struct exchange x = {.words = words, .count = count, .op = GC_OP_RUN};
    if (exchange(node, &x))
        return 1;
    return (int)x.code;
}

// ---- warm boot ----

// The kernel and every program of the boot image are of one build (R10).
static void one_build(const struct file *kernel, const struct file *bootfs)
{
    char stamp[17], other[17];
    if (!push_stamp_find(kernel->data, kernel->item.size, stamp))
        die("the kernel has no build stamp");
    struct bootimg_entry e;
    for (uint32_t i = 0; bootimg_entry(bootfs->data, bootfs->item.size, i, &e); i++) {
        if (e.size > 4 && !memcmp(e.data, "\177ELF", 4) && push_stamp_find(e.data, e.size, other) &&
            strcmp(stamp, other))
            die("%.*s in the boot image is of build %s and the kernel of %s: nothing was pushed",
                (int)e.name_length, e.name, other, stamp);
    }
}

static void pause_ms(unsigned ms)
{
    struct timespec t = {.tv_sec = ms / 1000, .tv_nsec = (long)(ms % 1000) * 1000000};
    nanosleep(&t, nullptr);
}

static int warmboot_operation(const struct node *node, int argc, char **argv)
{
    static struct file file[3];
    unsigned files = 0;
    const struct file *kernel = nullptr, *bootfs = nullptr;
    static const char *const names[] = {"kernel=", "bootfs=", "cmdline="};
    for (int i = 0; i < argc; i++) {
        unsigned k = 0;
        while (k < 3 && strncmp(argv[i], names[k], strlen(names[k])))
            k++;
        if (k == 3 || files == 3)
            die("%s", usage);
        file[files] = load_file(fmt("warm/%.*s", (int)strlen(names[k]) - 1, names[k]),
                                argv[i] + strlen(names[k]));
        if (k == 0)
            kernel = &file[files];
        if (k == 1)
            bootfs = &file[files];
        files++;
    }
    if (files && (!kernel || !bootfs))
        die("a warm boot needs a kernel and a boot image together");
    struct status before;
    if (!read_status(node, &before, 0) || before.warm < 0)
        die("%s: no status%s", node->name,
            base_client(node->name) ? ": if the wire changed since its base, `vx update` it" : "");
    if (files) {
        one_build(kernel, bootfs);
        remote_set_check(bootfs->data, bootfs->item.size);
        int status = push_files(node, file, files);
        if (status)
            return status;
    }
    static const char *const words[] = {"warmboot"};
    struct exchange x = {.words = words, .count = 1, .op = GC_OP_WARMBOOT};
    uint64_t asked = now();
    if (exchange(node, &x))
        return 1;
    struct status s;
    for (;;) {
        pause_ms(100);
        if (read_status(node, &s, ATTEMPT) && s.warm == before.warm + 1)
            break;
        if (now() - asked > BOOT_WAIT)
            die("%s did not come back: it resets to its committed system", node->name);
    }
    printf("vx: warm boot %ld ready %.3f s after the request\n", s.warm,
           (double)(now() - asked) / 1e9);
    // Reached, so it is kept from its deadline (platform §4.2).
    const char *commit[] = {"commit", fmt("stamp=%s", s.build)};
    struct exchange confirm = {.words = commit, .count = 2, .op = GC_OP_COMMIT};
    return exchange(node, &confirm);
}

int push_command(int argc, char **argv)
{
    bool push = !strcmp(argv[0], "push"), run = !strcmp(argv[0], "run"),
         warm = !strcmp(argv[0], "warmboot");
    if (!push && !run && !warm)
        return -1;
    if (argc < 2)
        die("%s", usage);
    struct node node = find(argv[1]);
    // A warm boot is confirmed by the new system, which an old client may not
    // be able to talk to: across a change of the wire, `update` is the way.
    if (!warm)
        base_fallback(argv[1], argc, argv);
    return push  ? push_operation(&node, argc - 2, argv + 2)
           : run ? run_operation(&node, argc - 2, argv + 2)
                 : warmboot_operation(&node, argc - 2, argv + 2);
}
