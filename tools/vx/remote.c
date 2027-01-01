// SPDX-License-Identifier: BSD-2-Clause
#include <remoteset/remoteset.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <signal.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <gateconn/gateconn.h>
#include <sha256/sha256.h>

#include "export.h"
#include "ops.h"
#include "remote.h"
#include "serve.h"
#include "vx.h"

static const char usage[] = "usage: vx key\n"
                            "       vx status|log|panic-record NODE\n"
                            "       vx warmboot|rollback NODE\n"
                            "       vx reboot NODE [other N]\n"
                            "       vx commit NODE stamp=S\n"
                            "       vx update NODE [tries=N] [mode=confirmed|auto|manual]\n"
                            "       vx update-loader NODE\n"
                            "       vx trust NODE KEY ROLES NAME\n"
                            "       vx untrust NODE KEY\n"
                            "       vx export NODE TREE ls|cat|stat [PATH]\n"
                            "       vx serve NODE DIR [ADDRESS:]PORT";

char *remote_home(void)
{
    const char *set = getenv("VX_HOME");
    if (set && *set)
        return fmt("%s", set);
    const char *user = getenv("HOME");
    if (!user || !*user)
        die("set VX_HOME or HOME");
    return fmt("%s/.config/vectra", user);
}

void remote_random(uint8_t *out, size_t n)
{
    if (getentropy(out, n))
        die("no random bytes: %s", strerror(errno));
}

// The key at path, made there if there is none.
static void key_at(const char *path, uint8_t out[NOISE_KEY])
{
    size_t n = 0;
    char *have = read_file(path, &n);
    if (have) {
        if (n != NOISE_KEY)
            die("%s is not a key", path);
        memcpy(out, have, NOISE_KEY);
        free(have);
        return;
    }
    make_dirs(path);
    remote_random(out, NOISE_KEY);
    // Never over a key that is there, and never readable by another.
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0 || write(fd, out, NOISE_KEY) != NOISE_KEY || close(fd))
        die("cannot write %s: %s", path, strerror(errno));
}

void remote_key(uint8_t out[NOISE_KEY])
{
    key_at(fmt("%s/key", remote_home()), out);
}

void remote_node_key(const char *name, uint8_t private[NOISE_KEY], uint8_t public[NOISE_KEY])
{
    if (!*name || strchr(name, '/') || strchr(name, ' ') || *name == '.')
        die("'%s' is no node's name", name);
    key_at(fmt("%s/node/%s.key", remote_home(), name), private);
    crypto_x25519_public(public, private);
}

void remote_host_public(uint8_t out[32])
{
    uint8_t key[NOISE_KEY];
    remote_key(key);
    crypto_x25519_public(out, key);
    crypto_wipe(key, sizeof key);
}

// The value of `name=` in a line, up to the next space; null if it has none.
static char *field(const char *line, size_t length, const char *name)
{
    size_t k = strlen(name);
    for (size_t i = 0; i + k < length; i++) {
        if ((i && line[i - 1] != ' ') || strncmp(line + i, name, k) != 0 || line[i + k] != '=')
            continue;
        const char *v = line + i + k + 1;
        size_t n = 0;
        while (v + n < line + length && v[n] != ' ')
            n++;
        return fmt("%.*s", (int)n, v);
    }
    return nullptr;
}

void remote_node_set(const char *name, const char *address, const uint8_t key[32])
{
    char *path = fmt("%s/nodes", remote_home());
    size_t n = 0;
    char *old = read_file(path, &n);
    char hex[2 * NOISE_KEY];
    gw_key_format(key, hex);
    char *text = fmt("%s", "");
    for (char *at = old; at && *at;) {
        size_t length = strcspn(at, "\n");
        char *other = field(at, length, "name");
        if (other && strcmp(other, name) != 0)
            text = fmt("%s%.*s\n", text, (int)length, at);
        at += length + (at[length] == '\n');
    }
    text = fmt("%sname=%s addr=%s key=%.*s\n", text, name, address, 2 * NOISE_KEY, hex);
    make_dirs(path);
    write_file(path, text, strlen(text));
}

// A node by name: its address and public key.
void remote_find(const char *name, char **address, uint8_t key[32])
{
    char *path = fmt("%s/nodes", remote_home());
    size_t n = 0;
    char *text = read_file(path, &n);
    for (char *at = text; at && *at;) {
        size_t length = strcspn(at, "\n");
        char *other = field(at, length, "name");
        if (other && !strcmp(other, name)) {
            *address = field(at, length, "addr");
            char *hex = field(at, length, "key");
            if (!*address || !hex || !gw_key_parse(hex, strlen(hex), key))
                die("%s: the line for %s is not whole", path, name);
            return;
        }
        at += length + (at[length] == '\n');
    }
    die("no node '%s' in %s", name, path);
}

static uint64_t now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * GC_SECOND + (uint64_t)t.tv_nsec;
}

int remote_dial(const char *address)
{
    const char *colon = strrchr(address, ':');
    // A bare IPv6 address has more than one: it takes the default port. One with
    // a port is written [address]:port.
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
    int error = getaddrinfo(host, port, &hints, &found);
    if (error)
        die("%s: %s", address, gai_strerror(error));
    int fd = -1;
    for (struct addrinfo *a = found; a && fd < 0; a = a->ai_next) {
        fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd >= 0 && connect(fd, a->ai_addr, a->ai_addrlen)) {
            close(fd);
            fd = -1;
        }
    }
    freeaddrinfo(found);
    if (fd < 0)
        die("cannot connect to %s: %s", address, strerror(errno));
    return fd;
}

static void send_all(int fd, const uint8_t *p, size_t n)
{
    while (n) {
        ssize_t k = write(fd, p, n);
        if (k < 0 && errno == EINTR)
            continue;
        if (k <= 0)
            die("the connection broke");
        p += k;
        n -= (size_t)k;
    }
}

// What an update sends after its request, and where data that comes back goes.
struct io {
    const struct remote_file *file;
    unsigned files;
    char *capture; // null: stdout
    size_t captured, capture_cap;
};

#define PIECE 16384u // of one data record sent

// The records of the files, one after another, then the end.
struct sender {
    unsigned at;
    size_t offset;
    bool ended, broken;
    uint8_t record[GW_PREFIX + 1 + PIECE + CRYPTO_TAG];
    size_t length, sent;
};

static bool sending(const struct sender *s, const struct io *io)
{
    return io->files && !s->broken && (s->sent < s->length || !s->ended);
}

// As much as the socket takes now.
static void send_some(int fd, struct gc *c, struct sender *s, const struct io *io)
{
    if (s->sent == s->length) {
        while (s->at < io->files && s->offset == io->file[s->at].size)
            s->at++, s->offset = 0;
        if (s->at == io->files) {
            s->length = gc_send(c, GW_END, nullptr, 0, s->record, sizeof s->record, now());
            s->ended = true;
        } else {
            size_t left = io->file[s->at].size - s->offset, n = left < PIECE ? left : PIECE;
            s->length = gc_send(c, GW_DATA, io->file[s->at].data + s->offset, n, s->record,
                                sizeof s->record, now());
            s->offset += n;
        }
        s->sent = 0;
        if (!s->length)
            die("a record could not be sealed");
    }
    ssize_t k = send(fd, s->record + s->sent, s->length - s->sent, MSG_DONTWAIT);
    if (k > 0)
        s->sent += (size_t)k;
    else if (k < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
        s->broken = true; // it has said why, or will not
}

static char last_reply[256]; // what the last request was answered

// One request and what comes back, to stdout. 0 when the node said yes and the
// data, if any, was whole.
static int session(int fd, const uint8_t node[NOISE_KEY], enum gc_op op, const char *const *words,
                   unsigned count, struct io *io)
{
    static struct gc c;
    static uint8_t in[GW_FRAME_MAX], got[65536];
    uint8_t key[NOISE_KEY], ephemeral[NOISE_KEY], out[GW_PREFIX + 1 + GW_REQUEST_MAX + CRYPTO_TAG];
    uint8_t body[GW_REQUEST_MAX];
    size_t body_length = gw_request_build(body, sizeof body, words, count);
    if (!body_length)
        die("the request is too long");
    bool has_data = op == GC_OP_STATUS || op == GC_OP_LOG || op == GC_OP_PANIC_RECORD;

    remote_key(key);
    remote_random(ephemeral, sizeof ephemeral);
    gc_host(&c, in, sizeof in, key, node, ephemeral, out, now());
    crypto_wipe(key, sizeof key);
    crypto_wipe(ephemeral, sizeof ephemeral);
    send_all(fd, out, GW_PREFIX + NOISE_MESSAGE1);

    int status = -1; // no reply yet
    static struct sender s;
    s = (struct sender){};
    bool requested = false;
    for (;;) {
        uint64_t t = now(), at = gc_deadline(&c);
        int wait = at == GC_NEVER ? -1 : at <= t ? 0 : (int)((at - t) / 1000000 + 1);
        bool writing = requested && sending(&s, io);
        struct pollfd p = {.fd = fd, .events = (short)(POLLIN | (writing ? POLLOUT : 0))};
        int ready = poll(&p, 1, wait);
        if (ready < 0 && errno != EINTR)
            die("poll: %s", strerror(errno));
        const char *why = gc_expired(&c, now());
        if (why)
            die("%s", why);
        // A ping or pong goes between records, never inside one.
        size_t n = s.sent == s.length && !s.broken ? gc_control(&c, out, sizeof out, now()) : 0;
        if (n)
            send_all(fd, out, n);
        if (ready > 0 && writing && (p.revents & POLLOUT))
            send_some(fd, &c, &s, io);
        if (ready <= 0 || !(p.revents & (POLLIN | POLLHUP | POLLERR)))
            continue;
        ssize_t r = read(fd, got, sizeof got);
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0) {
            // A node says nothing to a key it does not know.
            if (status < 0)
                die("closed with no reply: this key may not be in the node's trust list");
            die("closed before the end");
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
                remote_pause();
                n = gc_send(&c, GW_REQUEST, body, body_length, out, sizeof out, now());
                send_all(fd, out, n);
                requested = true;
                break;
            case GC_REPLY:
                status = (int)item.status;
                snprintf(last_reply, sizeof last_reply, "%.*s", (int)item.length, item.data);
                if (item.length)
                    fprintf(status ? stderr : stdout, "%.*s%s", (int)item.length, item.data,
                            item.data[item.length - 1] == '\n' ? "" : "\n");
                if (status || !has_data)
                    return status ? 1 : 0;
                break;
            case GC_DATA:
                if (!io->capture) {
                    fwrite(item.data, 1, item.length, stdout);
                    fflush(stdout); // a log follows
                } else if (item.length < io->capture_cap - io->captured) {
                    memcpy(io->capture + io->captured, item.data, item.length);
                    io->captured += item.length;
                }
                break;
            case GC_END:
                return status ? 1 : 0;
            default:
                die("%s", item.why ? item.why : "a record out of place");
            }
        }
    }
}

static int converse(const char *name, enum gc_op op, const char *const *words, unsigned count,
                    struct io *io)
{
    char *address;
    uint8_t node[NOISE_KEY];
    remote_find(name, &address, node);
    signal(SIGPIPE, SIG_IGN);
    int fd = remote_dial(address);
    int status = session(fd, node, op, words, count, io);
    close(fd);
    return status;
}

char *remote_status(const char *node)
{
    static char text[16384];
    struct io io = {.capture = text, .capture_cap = sizeof text};
    static const char *const words[] = {"status"};
    memset(text, 0, sizeof text);
    return converse(node, GC_OP_STATUS, words, 1, &io) ? nullptr : text;
}

void remote_set_check(const uint8_t *bootfs, size_t size)
{
    const char *why = remote_set_missing(bootfs, size);
    if (!why)
        return;
    if (!getenv("VX_FORCE_REMOTE_SET"))
        die("refused: %s", why);
    fprintf(stderr, "vx: sent though %s\n", why);
}

void remote_pause(void)
{
    const char *path = getenv("VX_PAUSE");
    if (!path)
        return;
    fprintf(stderr, "vx: paused\n");
    fflush(stderr);
    while (access(path, F_OK))
        usleep(50000);
}

static const char *digest(const struct remote_file *f)
{
    uint8_t hash[32];
    struct sha256 h;
    sha256_init(&h);
    sha256_update(&h, f->data, f->size);
    sha256_final(&h, hash);
    char hex[65];
    for (int i = 0; i < 32; i++)
        snprintf(hex + 2 * i, 3, "%02x", hash[i]);
    return fmt("%zu:%s", f->size, hex);
}

int remote_update(const char *node, const char *const *settings, unsigned count,
                  const struct remote_file *file, unsigned files)
{
    const struct remote_file *kernel = nullptr, *bootfs = nullptr;
    for (unsigned i = 0; i < files; i++) {
        if (!strcmp(file[i].name, "kernel.elf"))
            kernel = &file[i];
        if (!strcmp(file[i].name, "bootfs.img"))
            bootfs = &file[i];
    }
    // What costs nothing to refuse first, then the faults (R11).
    if (bootfs)
        remote_set_check(bootfs->data, bootfs->size);
    faults_gate(node, kernel, bootfs);
    const char *word[GW_WORDS_MAX] = {"update"};
    unsigned n = 1;
    bool tries = false, mode = false;
    for (unsigned i = 0; i < count; i++) {
        tries |= !strncmp(settings[i], "tries=", 6);
        mode |= !strncmp(settings[i], "mode=", 5);
        if ((strncmp(settings[i], "tries=", 6) && strncmp(settings[i], "mode=", 5)) || n > 2)
            die("%s", usage);
        word[n++] = settings[i];
    }
    if (!tries)
        word[n++] = "tries=3";
    if (!mode)
        word[n++] = "mode=confirmed";
    word[n++] = fmt("build=%llu", (unsigned long long)time(nullptr));
    for (unsigned i = 0; i < files; i++)
        word[n++] = fmt("%s=%s", file[i].name, digest(&file[i]));
    struct io io = {.file = file, .files = files};
    return converse(node, GC_OP_UPDATE, word, n, &io);
}

int remote_update_loader(const char *node, const struct remote_file *loader)
{
    const char *word[] = {"update-loader", digest(loader)};
    struct io io = {.file = loader, .files = 1};
    return converse(node, GC_OP_UPDATE_LOADER, word, 2, &io);
}

const char *const remote_slot_files[REMOTE_SLOT_FILES] = {"boot.efi", "kernel.elf", "bootfs.img",
                                                          "cmdline"};

// `update NODE from=DIR ...` (with --stage, staged alone) and `update-loader NODE from=FILE`: what
// is already built is pushed. -1: to be built first.
static int from_disk(int argc, char **argv)
{
    bool loader = !strcmp(argv[0], "update-loader");
    const char *from = nullptr;
    const char *settings[4];
    unsigned count = 0;
    bool stage = false;
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "--stage"))
            stage = true;
        else if (!strncmp(argv[i], "from=", 5))
            from = argv[i] + 5;
        else if (count < 4)
            settings[count++] = argv[i];
    }
    if (!from || argc < 2)
        return -1;
    struct remote_file file[REMOTE_SLOT_FILES];
    unsigned files = loader ? 1 : REMOTE_SLOT_FILES;
    for (unsigned i = 0; i < files; i++) {
        const char *path = loader ? from : fmt("%s/%s", from, remote_slot_files[i]);
        size_t size = 0;
        const char *data = read_file(path, &size);
        if (!data)
            die("cannot read %s", path);
        file[i] = (struct remote_file){remote_slot_files[i], (const uint8_t *)data, size};
    }
    if (loader)
        return count ? (die("%s", usage), 2) : remote_update_loader(argv[1], &file[0]);
    return flow_update(argv[1], settings, count, file, files, stage);
}

int remote_command(int argc, char **argv)
{
    if (!strcmp(argv[0], "update") || !strcmp(argv[0], "update-loader"))
        return from_disk(argc, argv);
    if (!strcmp(argv[0], "export"))
        return export_command(argc, argv);
    if (!strcmp(argv[0], "serve"))
        return serve_command(argc, argv);
    if (!strcmp(argv[0], "key")) {
        if (argc != 1)
            die("%s", usage);
        uint8_t public[NOISE_KEY];
        char hex[2 * NOISE_KEY];
        remote_host_public(public);
        gw_key_format(public, hex);
        printf("%.*s\n", 2 * NOISE_KEY, hex);
        return 0;
    }
    static const char *const names[] = {"status",   "log",    "panic-record", "warmboot", "reboot",
                                        "rollback", "commit", "trust",        "untrust"};
    bool known = false;
    for (size_t i = 0; i < sizeof names / sizeof *names; i++)
        known |= !strcmp(argv[0], names[i]);
    if (!known)
        return -1;
    if (argc < 2 || argc > GW_WORDS_MAX)
        die("%s", usage);
    struct gw_request request = {.count = (unsigned)argc - 1, .word = {argv[0]}};
    for (int i = 2; i < argc; i++)
        request.word[i - 1] = argv[i];
    enum gc_op op;
    if (!gc_op_parse(&request, &op)) // before anything is looked up or dialled
        die("%s", usage);
    base_fallback(argv[1], argc, argv);
    struct io io = {};
    int status = converse(argv[1], op, request.word, request.count, &io);
    // A commit that holds makes what was staged the base (R12). One that
    // confirms a warm boot commits no slot.
    if (!status && op == GC_OP_COMMIT && !strstr(last_reply, "no slot committed") &&
        !strncmp(request.word[1], "stamp=", 6))
        base_committed(argv[1], request.word[1] + 6);
    return status;
}
