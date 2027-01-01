// SPDX-License-Identifier: BSD-2-Clause
// vx on the host against a node in QEMU (M05-1 §7): the commands themselves,
// run as the host user runs them, and the connections no command makes. Every
// key is made for the run and kept under the build directory.
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#include <bootimg/bootimg.h>
#include <gateconn/gateconn.h>
#include <slot/slot.h>

#include "exporttest.h"
#include "gatetest.h"
#include "remote.h"

static uint8_t node_private[NOISE_KEY];

static void fresh(uint8_t *out, size_t n)
{
    if (getentropy(out, n))
        die("no random bytes");
}

static char *home_of(struct config *c, const char *arch, const char *name)
{
    return fmt("%s/%s/gate-%s/%s", c->build_dir, c->variant, arch, name);
}

// A home of the run's own with a new key, and VX_HOME set to it.
static void new_home(const char *home)
{
    struct list rm = {};
    push(&rm, "/bin/rm");
    push(&rm, "-rf");
    push(&rm, home);
    run_checked(&rm);
    if (setenv("VX_HOME", home, 1))
        die("cannot set VX_HOME");
}

// Gives one of the image's fixed-size files its contents.
static void set_file(struct image_file *files, size_t count, const char *path, const uint8_t *data,
                     size_t size)
{
    for (size_t i = 0; i < count; i++) {
        if (!strcmp(files[i].path, path)) {
            files[i].data = data;
            files[i].size = size;
            return;
        }
    }
    die("no %s in the image", path);
}

void gate_node_public(uint8_t out[32])
{
    crypto_x25519_public(out, node_private);
}

void gate_files(struct config *c, const char *arch, bool import, struct image_file *files,
                size_t count)
{
    enum { COPY = 4096 };
    static uint8_t key_file[COPY], trust_file[COPY];
    new_home(home_of(c, arch, "host"));
    fresh(node_private, sizeof node_private);
    uint8_t host[NOISE_KEY];
    remote_host_public(host);
    char hex[2 * NOISE_KEY];
    gw_key_format(host, hex);
    char *trust = fmt("key=%.*s role=admin name=host\n", 2 * NOISE_KEY, hex);
    if (import) {
        // The host is also a server to import from, and "wrong" names a key
        // that nobody holds.
        uint8_t other[NOISE_KEY];
        fresh(other, sizeof other);
        char wrong[2 * NOISE_KEY];
        gw_key_format(other, wrong);
        trust = fmt("key=%.*s role=admin,server name=host\nkey=%.*s role=server name=wrong\n",
                    2 * NOISE_KEY, hex, 2 * NOISE_KEY, wrong);
    }
    if (!slot_envelope_encode(1, node_private, sizeof node_private, key_file, COPY) ||
        !slot_envelope_encode(1, trust, strlen(trust), trust_file, COPY))
        die("a node file does not fit");
    set_file(files, count, "vectra/node/key.0", key_file, COPY);
    set_file(files, count, "vectra/node/trust.0", trust_file, COPY);
}

static uint64_t now_ns(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * GC_SECOND + (uint64_t)t.tv_nsec;
}

// Nothing here is given a time of its own: a slow machine is waited for, and the
// run's limit is the only watchdog. Its host side stops a little before it, so
// that what was being waited for is said.
uint64_t gate_until;

static bool over(void)
{
    return now_ns() >= gate_until;
}

// ---- the commands ----

struct command {
    int pid, fd;
    char out[16384];
    size_t n;
};

// Starts `vx <words...>` with this home; the words end with a null.
static void start(struct config *c, struct command *k, const char *home, const char *const *words)
{
    struct list a = {};
    push(&a, fmt("%s/build/host/vx", c->tools.root));
    for (; *words; words++)
        push(&a, *words);
    int fd[2];
    if (pipe(fd) || setenv("VX_HOME", home, 1))
        die("cannot run vx");
    *k = (struct command){.fd = fd[0]};
    k->pid = spawn(a.v, fd[1], fd[1]);
    close(fd[1]);
}

// Reads until the output has `want` (or, with none, ends). False: the run's time
// ran out, or it ended without it.
static bool follow(struct command *k, const char *want)
{
    for (;;) {
        if (want && strstr(k->out, want))
            return true;
        if (over())
            return false;
        struct pollfd p = {.fd = k->fd, .events = POLLIN};
        if (poll(&p, 1, 200) <= 0)
            continue;
        // Full: the oldest half goes.
        if (k->n >= sizeof k->out - 1) {
            memmove(k->out, k->out + sizeof k->out / 2, k->n - sizeof k->out / 2);
            k->n -= sizeof k->out / 2;
        }
        ssize_t got = read(k->fd, k->out + k->n, sizeof k->out - 1 - k->n);
        if (got <= 0)
            return !want;
        k->n += (size_t)got;
        k->out[k->n] = '\0';
    }
}

// Its exit status, or -1 if it did not end in time.
static int finish(struct command *k)
{
    bool ended = follow(k, nullptr);
    close(k->fd);
    if (!ended) {
        kill_child(k->pid);
        return -1;
    }
    return wait_child(k->pid);
}

// Runs a command: it must exit with `status` and say `want`.
static const char *expect(struct config *c, const char *home, const char *const *words, int status,
                          const char *want)
{
    static struct command k;
    start(c, &k, home, words);
    int got = finish(&k);
    if (got == status && strstr(k.out, want))
        return nullptr;
    fprintf(stderr, "vx: gate: `vx %s %s` exited %d, expected %d and \"%s\":\n%s\n", words[0],
            words[1], got, status, want, k.out);
    return "a command did not answer as expected";
}

#define RUN(home, status, want, ...)                                                               \
    do {                                                                                           \
        const char *e =                                                                            \
            expect(c, home, (const char *const[]){__VA_ARGS__, nullptr}, status, want);            \
        if (e)                                                                                     \
            return e;                                                                              \
    } while (0)

// ---- the connections no command makes ----

static int dial(uint16_t port)
{
    int s = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {
        .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK), .sin_port = htons(port)};
    if (s < 0 || connect(s, (struct sockaddr *)&a, sizeof a))
        die("gate: the host could not connect");
    return s;
}

static bool put(int s, const uint8_t *p, size_t n)
{
    return write(s, p, n) == (ssize_t)n;
}

// What comes until the other end closes, or `want` bytes have: -1 when neither
// happens in the run's time. A reset is a close.
static ssize_t take(int s, uint8_t *out, size_t size, size_t want)
{
    size_t n = 0;
    while (n < want) {
        if (over())
            return -1;
        struct pollfd p = {.fd = s, .events = POLLIN};
        if (poll(&p, 1, 100) <= 0)
            continue;
        ssize_t got = read(s, out + n, size - n);
        if (got <= 0)
            break;
        n += (size_t)got;
    }
    return (ssize_t)n;
}

// The host's message 1 with this key.
static void message1(struct gc *g, uint8_t *buffer, size_t size, const uint8_t key[NOISE_KEY],
                     uint8_t out[GW_PREFIX + NOISE_MESSAGE1])
{
    uint8_t node[NOISE_KEY], ephemeral[NOISE_KEY];
    crypto_x25519_public(node, node_private);
    fresh(ephemeral, sizeof ephemeral);
    gc_host(g, buffer, size, key, node, ephemeral, out, now_ns());
}

// A key that is not listed gets no byte (§7).
static const char *unknown_key(uint16_t port)
{
    static struct gc g;
    static uint8_t in[GW_FRAME_MAX];
    uint8_t key[NOISE_KEY], m1[GW_PREFIX + NOISE_MESSAGE1], got[256];
    fresh(key, sizeof key);
    message1(&g, in, sizeof in, key, m1);
    int s = dial(port);
    ssize_t n = put(s, m1, sizeof m1) ? take(s, got, sizeof got, sizeof got) : -1;
    close(s);
    return n == 0 ? nullptr : "an unknown key was answered";
}

// Junk of the size of a message 1.
static const char *junk(uint16_t port)
{
    uint8_t m1[GW_PREFIX + NOISE_MESSAGE1], got[256];
    fresh(m1, sizeof m1);
    gw_put_prefix(m1, NOISE_MESSAGE1);
    int s = dial(port);
    ssize_t n = put(s, m1, sizeof m1) ? take(s, got, sizeof got, sizeof got) : -1;
    close(s);
    return n == 0 ? nullptr : "junk was answered";
}

// A recorded connection played again: message 2 comes, since message 1 can be
// replayed, and then the old request does not open: nothing is done.
static const char *replay(uint16_t port)
{
    static struct gc g;
    static uint8_t in[GW_FRAME_MAX], got[65536];
    uint8_t key[NOISE_KEY], m1[GW_PREFIX + NOISE_MESSAGE1], record[256];
    size_t n = 0;
    char *path = fmt("%s/key", getenv("VX_HOME"));
    char *have = read_file(path, &n);
    if (!have || n != NOISE_KEY)
        return "the host has no key";
    memcpy(key, have, NOISE_KEY);
    message1(&g, in, sizeof in, key, m1);

    int s = dial(port);
    static const char *const words[] = {"status"};
    uint8_t body[64];
    size_t body_length = gw_request_build(body, sizeof body, words, 1), length = 0;
    struct gc_item item;
    ssize_t r = put(s, m1, sizeof m1) ? take(s, got, sizeof got, GW_PREFIX + NOISE_MESSAGE2) : -1;
    const uint8_t *at = got;
    size_t left = r > 0 ? (size_t)r : 0;
    if (gc_input(&g, &at, &left, &item) != GC_OPEN) {
        close(s);
        return "no message 2 for a listed key";
    }
    length = gc_send(&g, GW_REQUEST, body, body_length, record, sizeof record, now_ns());
    bool replied = false;
    if (length && put(s, record, length)) {
        r = take(s, got, sizeof got, sizeof got); // to its end
        at = got;
        left = r > 0 ? (size_t)r : 0;
        replied = gc_input(&g, &at, &left, &item) == GC_REPLY && !item.status;
    }
    close(s);
    if (!replied)
        return "a status by hand was not answered";

    s = dial(port);
    r = put(s, m1, sizeof m1) ? take(s, got, sizeof got, GW_PREFIX + NOISE_MESSAGE2) : -1;
    bool second = r == GW_PREFIX + NOISE_MESSAGE2 && put(s, record, length);
    ssize_t after = second ? take(s, got, sizeof got, sizeof got) : -1;
    close(s);
    if (!second)
        return "a replayed message 1 got no message 2";
    return after == 0 ? nullptr : "a replayed request was answered";
}

// A run asked for and walked away from at once, before any reply.
const char *gate_drop_run(uint16_t port)
{
    static struct gc g;
    static uint8_t in[GW_FRAME_MAX], got[1024];
    uint8_t key[NOISE_KEY], m1[GW_PREFIX + NOISE_MESSAGE1], record[256];
    size_t n = 0;
    char *have = read_file(fmt("%s/key", getenv("VX_HOME")), &n);
    if (!have || n != NOISE_KEY)
        return "the host has no key";
    memcpy(key, have, NOISE_KEY);
    message1(&g, in, sizeof in, key, m1);
    int s = dial(port);
    static const char *const words[] = {"run", "pushed", "hang"};
    uint8_t body[64];
    size_t body_length = gw_request_build(body, sizeof body, words, 3);
    struct gc_item item;
    ssize_t r = put(s, m1, sizeof m1) ? take(s, got, sizeof got, GW_PREFIX + NOISE_MESSAGE2) : -1;
    const uint8_t *at = got;
    size_t left = r > 0 ? (size_t)r : 0;
    if (gc_input(&g, &at, &left, &item) != GC_OPEN) {
        close(s);
        return "no message 2 for a listed key";
    }
    size_t length = gc_send(&g, GW_REQUEST, body, body_length, record, sizeof record, now_ns());
    bool sent = length && put(s, record, length);
    close(s);
    return sent ? nullptr : "a run could not be sent";
}

// One source past its bound loses its oldest; the rest are closed at their
// deadline (§6).
static const char *limits(uint16_t port)
{
    enum { OPEN = 6, KEPT = 4 };
    int s[OPEN];
    uint8_t byte;
    uint64_t last = 0; // when the newest was dialled
    for (int i = 0; i < OPEN; i++) {
        last = now_ns();
        s[i] = dial(port);
        usleep(200000); // in order
    }
    const char *failure = nullptr;
    for (int i = 0; i < OPEN - KEPT && !failure; i++) {
        if (take(s[i], &byte, 1, 1) != 0)
            failure = "the oldest of one source was not dropped";
    }
    // Early only if the node cannot yet have reached its deadline for it: on a
    // slow machine a close this late says nothing.
    struct pollfd p = {.fd = s[OPEN - 1], .events = POLLIN};
    if (!failure && poll(&p, 1, 1000) > 0 && now_ns() - last < GC_OPEN_DEADLINE * 4 / 5)
        failure = "a connection within the bound was closed early";
    for (int i = OPEN - KEPT; i < OPEN && !failure; i++) {
        if (take(s[i], &byte, 1, 1) != 0)
            failure = "a slow handshake was not closed";
    }
    for (int i = 0; i < OPEN; i++)
        close(s[i]);
    return failure;
}

void gate_node(struct config *c, const char *arch, uint16_t port)
{
    uint8_t node[NOISE_KEY];
    crypto_x25519_public(node, node_private);
    if (setenv("VX_HOME", home_of(c, arch, "host"), 1))
        die("cannot set VX_HOME");
    remote_node_set("test", fmt("127.0.0.1:%u", port), node);
}

void gate_done_key(char out[65])
{
    uint8_t private[NOISE_KEY], public[NOISE_KEY];
    fresh(private, sizeof private);
    crypto_x25519_public(public, private);
    gw_key_format(public, out);
}

const char *gate_peer(struct config *c, const char *arch, uint16_t port)
{
    signal(SIGPIPE, SIG_IGN);
    const char *host = home_of(c, arch, "host"), *other = home_of(c, arch, "other");
    uint8_t node[NOISE_KEY], key[NOISE_KEY];
    crypto_x25519_public(node, node_private);
    char *address = fmt("127.0.0.1:%u", port);
    new_home(other);
    remote_host_public(key);
    remote_node_set("test", address, node);
    char hex[2 * NOISE_KEY + 1] = {}, own[2 * NOISE_KEY + 1] = {};
    gw_key_format(key, hex);
    setenv("VX_HOME", host, 1);
    remote_host_public(key);
    remote_node_set("test", address, node);
    gw_key_format(key, own);

    const char *arch_line = fmt("arch=%s", arch);
    RUN(host, 0, "build=", "status", "test");
    RUN(host, 0, arch_line, "status", "test");
    RUN(host, 0, "factotum running", "status", "test");

    static struct command log;
    start(c, &log, host, (const char *const[]){"log", "test", nullptr});
    bool seen = follow(&log, "gate: listening") && strstr(log.out, "seq=");
    close(log.fd);
    kill_child(log.pid);
    if (!seen) {
        fprintf(stderr, "%s\n", log.out);
        return "`vx log` did not give the log";
    }

    // A key nobody listed.
    RUN(other, 1, "closed with no reply", "status", "test");
    const char *failure = unknown_key(port);
    if (!failure)
        failure = junk(port);
    setenv("VX_HOME", host, 1);
    if (!failure)
        failure = replay(port);
    if (!failure)
        failure = limits(port);
    if (failure)
        return failure;

    // Trees served over 9P, to any listed key.
    failure = export_peer();
    if (failure)
        return failure;
    RUN(host, 0, "seq=", "export", "test", "log", "cat", "log");
    RUN(host, 0, "manifests", "export", "test", "boot", "ls");
    RUN(host, 1, "no such export", "export", "test", "factotum", "ls");
    RUN(other, 1, "closed with no reply", "export", "test", "log", "ls");

    // Roles and the list.
    RUN(host, 1, "stamp: the running build is", "commit", "test", "stamp=0000000000000000");
    RUN(host, 1, "that would leave no admin", "untrust", "test", own);
    RUN(host, 0, "done", "trust", "test", hex, "terminal", "second");
    RUN(other, 0, "trust=2", "status", "test");
    RUN(other, 1, "role does not allow", "reboot", "test");
    RUN(other, 1, "role does not allow", "trust", "test", own, "terminal", "x");
    RUN(other, 0, "slots=", "export", "test", "log", "cat", "status");

    // Untrusting a key closes what it has open: its log ends.
    static struct command watching;
    start(c, &watching, other, (const char *const[]){"log", "test", nullptr});
    if (!follow(&watching, "seq="))
        return "the second key's log did not start";
    RUN(host, 0, "done", "untrust", "test", hex);
    if (finish(&watching) != 1)
        return "an untrusted key's connection was not closed";
    RUN(other, 1, "closed with no reply", "status", "test");

    // The guest's sign that the host is done.
    RUN(host, 0, "done", "trust", "test", hex, "terminal", "done");
    return nullptr;
}

const char *gate_peer6(struct config *c, const char *arch, uint16_t port)
{
    gate_node(c, arch, port);
    const char *host = home_of(c, arch, "host");
    RUN(host, 0, "factotum running", "status", "test");
    return nullptr;
}

// ---- updates (M05-3) ----

// What `vx status` says once the node, which may be on its way down or up, says
// `want`; null if it never does.
static const char *status_until(struct config *c, const char *home, const char *want)
{
    static struct command k;
    do {
        start(c, &k, home, (const char *const[]){"status", "test", nullptr});
        if (!finish(&k) && strstr(k.out, want))
            return k.out;
        usleep(500000);
    } while (!over());
    fprintf(stderr, "vx: update: status never said \"%s\"; last:\n%s\n", want, k.out);
    return nullptr;
}

#define STATUS(want)                                                                               \
    do {                                                                                           \
        if (!(status = status_until(c, host, want)))                                               \
            return "the node did not come to what was expected";                                   \
    } while (0)

#define HAS(want)                                                                                  \
    do {                                                                                           \
        if (!strstr(status, want)) {                                                               \
            fprintf(stderr, "vx: update: status lacks \"%s\":\n%s\n", want, status);               \
            return "status did not say what was expected";                                         \
        }                                                                                          \
    } while (0)

const char *update_peer(struct config *c, const char *arch, uint16_t port, bool falls_back,
                        const char *dir, const char *stamp)
{
    signal(SIGPIPE, SIG_IGN);
    const char *host = home_of(c, arch, "host");
    uint8_t node[NOISE_KEY], other[NOISE_KEY];
    crypto_x25519_public(node, node_private);
    setenv("VX_HOME", host, 1);
    remote_node_set("test", fmt("127.0.0.1:%u", port), node);
    fresh(other, sizeof other);
    char hex[2 * NOISE_KEY + 1] = {};
    gw_key_format(other, hex);
    const char *from = fmt("from=%s", dir), *build = fmt("build=%s", stamp),
               *commit = fmt("stamp=%s", stamp), *status;

    STATUS("slot=a");
    HAS("trial=0");
    HAS("running=a");
    if (strstr(status, build))
        return "the update is the build that runs: nothing would be shown";

    RUN(host, 0, "staged", "update", "test", "--stage", falls_back ? "tries=1" : "tries=3", from);
    STATUS("slot-b manifest=ok");
    HAS("state=trial");
    HAS("slot=a");
    // What is staged is not yet what runs.
    RUN(host, 1, "stamp: the running build is", "commit", "test", commit);

    RUN(host, 0, "ok", "reboot", "test");
    STATUS("slot=b");
    HAS("trial=1");
    HAS("confirmed=0");
    HAS(build);

    if (!falls_back) {
        RUN(host, 0, "ok", "commit", "test", commit);
        STATUS("state=committed");
        HAS("confirmed=1");
        // The client that staged this base is kept with it (R12), and is what
        // talks to the node when ours cannot.
        setenv("VX_TEST_OLD_BASE", "1", 1);
        const char *old = expect(c, host, (const char *const[]){"status", "test", nullptr}, 0,
                                 "using the one kept with its base");
        unsetenv("VX_TEST_OLD_BASE");
        if (old)
            return old;
        // A commit that holds: the next boot is it, and no trial. A trust list
        // written now is on the disk.
        RUN(host, 0, "done", "trust", "test", hex, "terminal", "kept");
        RUN(host, 0, "ok", "reboot", "test");
        STATUS("trial=0");
        HAS("slot=b");
        HAS("trust=2");
        HAS(build);
        // update-loader: this loader with something after it, so that the swap
        // can be told on the disk. QEMU's firmware starts the other copy.
        struct remote_file loader;
        update_loader_file(c, arch, &loader);
        size_t size = loader.size + sizeof LOADER_MARK;
        uint8_t *bytes = xalloc(size);
        memcpy(bytes, loader.data, loader.size);
        memcpy(bytes + loader.size, LOADER_MARK, sizeof LOADER_MARK);
        const char *path = fmt("%s/loader.new", dir);
        write_file(path, bytes, size);
        RUN(host, 0, "", "update-loader", "test", fmt("from=%s", path));
        STATUS("trial=0");
    } else {
        // On trial nothing that both slots read is written.
        RUN(host, 0, "in memory only", "trust", "test", hex, "terminal", "lost");
        RUN(host, 1, "trialRunning", "update", "test", "--stage", from);
        // Not committed, and one try: the next boot is the old one.
        RUN(host, 0, "ok", "reboot", "test");
        STATUS("slot=a");
        HAS("state=failed");
        HAS("trust=1");
    }
    return nullptr;
}

// ---- for the scenarios of trialtest.c ----

const char *gate_command(struct config *c, const char *arch, const char *const *words, int status,
                         const char *want)
{
    return expect(c, home_of(c, arch, "host"), words, status, want);
}

const char *gate_status(struct config *c, const char *arch, const char *want)
{
    return status_until(c, home_of(c, arch, "host"), want);
}

// ---- faults (remote-loop §8) ----

bool monitor_command(uint16_t port, const char *command)
{
    int s = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {
        .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK), .sin_port = htons(port)};
    if (s < 0 || connect(s, (struct sockaddr *)&a, sizeof a)) {
        close(s);
        return false;
    }
    char *line = fmt("%s\n", command);
    bool sent = write(s, line, strlen(line)) == (ssize_t)strlen(line);
    // The prompt comes twice: as it greets, and when the command is done. What
    // is typed comes back with an escape sequence for every character, so only
    // the tail is kept.
    char out[512] = {};
    size_t n = 0;
    unsigned prompts = 0;
    bool failed = false;
    while (sent && prompts < 2 && !over()) {
        if (n > sizeof out / 2) {
            memmove(out, out + n - 8, 8);
            n = 8;
        }
        struct pollfd p = {.fd = s, .events = POLLIN};
        if (poll(&p, 1, 100) <= 0)
            continue;
        ssize_t got = read(s, out + n, sizeof out / 2 - 1);
        if (got <= 0)
            break;
        size_t from = n > 5 ? n - 5 : 0; // a prompt may be split
        n += (size_t)got;
        out[n] = '\0';
        for (const char *at = out + from; (at = strstr(at, "(qemu)")); at++)
            prompts++;
        failed = failed || strstr(out + from, "Error");
    }
    close(s);
    return sent && prompts >= 2 && !failed;
}

// `vx log` until a line holds `want`; a log that ends is asked for again.
static bool log_until(struct config *c, const char *home, const char *want)
{
    static struct command k;
    do {
        start(c, &k, home, (const char *const[]){"log", "test", nullptr});
        bool seen = follow(&k, want);
        close(k.fd);
        kill_child(k.pid);
        (void)wait_child(k.pid);
        if (seen)
            return true;
        usleep(500000);
    } while (!over());
    fprintf(stderr, "vx: fault: the log never said \"%s\"\n", want);
    return false;
}

static void end_command(struct command *k)
{
    close(k->fd);
    kill_child(k->pid);
    (void)wait_child(k->pid);
}

// Starts a command that is to wait before it goes on (remote_pause).
static bool start_paused(struct config *c, struct command *k, const char *home, const char *release,
                         const char *const *words)
{
    unlink(release);
    setenv("VX_PAUSE", release, 1);
    start(c, k, home, words);
    unsetenv("VX_PAUSE");
    if (follow(k, "vx: paused"))
        return true;
    fprintf(stderr, "vx: fault: `vx %s` did not pause:\n%s\n", words[0], k->out);
    return false;
}

#define LINK(state)                                                                                \
    do {                                                                                           \
        if (!monitor_command(monitor, "set_link net0 " state))                                     \
            return "the monitor did not set the link " state;                                      \
    } while (0)

// The connection is cut part way through a push: nothing is installed, and the
// next push works.
static const char *drop_push(struct config *c, const char *arch, const char *host, uint16_t monitor)
{
    const char *program = fmt("%s/%s/%s-user/pushed/pushed", c->build_dir, c->variant, arch);
    size_t size = 0;
    const char *data = read_file(program, &size);
    if (!data)
        return "no program to push";
    // Large enough to be part way when the link goes: the ELF file, then zeros.
    size_t large = size + (2u << 20);
    uint8_t *padded = xalloc(large);
    memcpy(padded, data, size);
    const char *path = fmt("%s/%s/fault-%s/large", c->build_dir, c->variant, arch),
               *release = fmt("%s/%s/fault-%s/release", c->build_dir, c->variant, arch);
    make_dirs(path);
    write_file(path, padded, large);
    free(padded);
    static struct command k;
    if (!start_paused(c, &k, host, release,
                      (const char *const[]){"push", "test", fmt("bin/pushed=%s", path), nullptr}))
        return "a push could not be held part way";
    LINK("off");
    write_file(release, "", 0);
    sleep(2);
    end_command(&k);
    if (strstr(k.out, "pushed "))
        return "a push ended though its link was down";
    sleep(3);
    LINK("on");
    // The node hears of the end once TCP gets through again.
    uint64_t since = now_ns();
    for (;;) {
        start(c, &k, host, (const char *const[]){"run", "test", "pushed", nullptr});
        int status = finish(&k);
        if (status == 1 && strstr(k.out, "push it first"))
            break;
        if (!status || over()) {
            fprintf(stderr, "vx: fault: after the dropped push, `run` said:\n%s\n", k.out);
            return "the dropped push did not leave the node as it was";
        }
        usleep(500000);
    }
    RUN(host, 3, "leaving with 3", "run", "test", program, "exit", "3");
    printf("vx: fault: pushed again %.1f s after the link came back\n",
           (double)(now_ns() - since) / 1e9);
    return nullptr;
}

// Waits for the runner to say that the log holds another of a line it watches
// for (tell_of in run.c), by its letter.
static bool told(int from, char what)
{
    while (!over()) {
        struct pollfd p = {.fd = from, .events = POLLIN};
        char byte;
        if (poll(&p, 1, 100) <= 0)
            continue;
        if (read(from, &byte, 1) != 1)
            return false;
        if (byte == what)
            return true;
    }
    return false;
}

// The link goes as a commit is sent: lost on the way there, the trial stands and
// a second commit works; lost on the way back, the trial is committed and the
// host learns it from `status`.
static const char *drop_commit(struct config *c, const char *arch, const char *host,
                               uint16_t monitor, const char *dir, const char *stamp, int log)
{
    const char *release = fmt("%s/%s/fault-%s/release", c->build_dir, c->variant, arch),
               *commit = fmt("stamp=%s", stamp), *status;
    static struct command k;
    RUN(host, 0, "staged", "update", "test", "--stage", "tries=3", fmt("from=%s", dir));
    RUN(host, 0, "ok", "reboot", "test");
    STATUS("slot=b");
    HAS("trial=1");

    const char *const words[] = {"commit", "test", commit, nullptr};
    if (!start_paused(c, &k, host, release, words))
        return "a commit could not be held";
    LINK("off");
    write_file(release, "", 0);
    // gate gives a request 10 s, by its clock: the link stays off until it says
    // that it has given this one up.
    bool gave_up = told(log, 't');
    end_command(&k);
    if (!gave_up)
        return "gate never gave up the commit it could not hear";
    LINK("on");
    STATUS("state=trial");
    HAS("confirmed=0");

    if (!start_paused(c, &k, host, release, words))
        return "a second commit could not be held";
    // What the node sends is held back from here on: the request reaches it.
    if (!monitor_command(monitor, "object_add filter-buffer,id=hold,netdev=net0,queue=rx,"
                                  "interval=1000000000"))
        return "the monitor did not hold the node's packets";
    write_file(release, "", 0);
    // The request has arrived, and been acted on, once the node says so.
    bool arrived = told(log, 'c');
    bool answered = strstr(k.out, "ok:") || strstr(k.out, "ok\n");
    end_command(&k);
    if (!monitor_command(monitor, "object_del hold"))
        return "the monitor did not let the node's packets go";
    if (!arrived)
        return "the second commit never reached the node";
    // Whatever the node sent is still held: none of it may have been read.
    if (answered)
        return "the commit's reply arrived: nothing was dropped";
    STATUS("state=committed");
    HAS("confirmed=1");
    return nullptr;
}

// Power is cut after step N of an update, six times over (M05-3 §4.1).
static const char *power_cuts(struct config *c, const char *host, const char *dir,
                              const char *stamp, int reset)
{
    const char *from = fmt("from=%s", dir), *build = fmt("build=%s", stamp), *status;
    static struct command k;
    STATUS("slot-a manifest=ok");
    for (unsigned n = 1; n <= 6; n++) {
        start(
            c, &k, host,
            (const char *const[]){"update", "test", "--stage", fmt("tries=%u", n), from, nullptr});
        struct pollfd p = {.fd = reset, .events = POLLIN};
        char byte;
        if (poll(&p, 1, (int)((gate_until - now_ns()) / 1000000)) <= 0 ||
            read(reset, &byte, 1) != 1) {
            end_command(&k);
            fprintf(stderr, "%s\n", k.out);
            return "the update never came to the step to cut at";
        }
        end_command(&k);
        STATUS("slot-a manifest=ok");
        if (n < 6) {
            // The running slot comes up, and no trial stands.
            HAS("slot=a");
            HAS("trial=0");
            HAS("state=committed");
            HAS("spare=0");
            HAS(n == 1 || n == 5 ? "slot-b manifest=ok" : "slot-b manifest=bad");
        } else {
            HAS("slot=b");
            HAS("trial=1");
            HAS("state=trial");
            HAS(build);
        }
        printf("vx: fault: cut after step %u: came up as it should\n", n);
        fflush(stdout);
    }
    RUN(host, 0, "ok", "commit", "test", fmt("stamp=%s", stamp));
    STATUS("state=committed");
    return nullptr;
}

// The same update but for gate, which its boot image then lacks.
static const char *without_gate(const char *dir)
{
    const char *other = fmt("%s-nogate", dir);
    for (unsigned i = 0; i < REMOTE_SLOT_FILES; i++) {
        size_t size = 0;
        const char *data = read_file(fmt("%s/%s", dir, remote_slot_files[i]), &size);
        if (!data)
            die("cannot read the update");
        const char *path = fmt("%s/%s", other, remote_slot_files[i]);
        make_dirs(path);
        if (strcmp(remote_slot_files[i], "bootfs.img") != 0) {
            write_file(path, data, size);
            continue;
        }
        static struct bootimg_file files[256];
        size_t n = 0;
        struct bootimg_entry e;
        for (uint32_t k = 0; bootimg_entry(data, size, k, &e) && n < 256; k++) {
            char *name = fmt("%.*s", (int)e.name_length, e.name);
            // Its manifest too: with that left in, the launcher refuses the
            // image at once, and no deadline is needed.
            if (strcmp(name, "bin/gate") != 0 && strcmp(name, "manifests/gate") != 0)
                files[n++] = (struct bootimg_file){name, e.data, e.size};
        }
        size_t length = bootimg_write(nullptr, 0, files, n);
        uint8_t *image = xalloc(length);
        bootimg_write(image, length, files, n);
        write_file(path, image, length);
        free(image);
    }
    return other;
}

const char *fault_peer(struct config *c, const char *arch, enum fault fault, uint16_t port,
                       uint16_t monitor, const char *dir, const char *stamp, int reset)
{
    signal(SIGPIPE, SIG_IGN);
    const char *host = home_of(c, arch, "host"), *status;
    const char *program = fmt("%s/%s/%s-user/pushed/pushed", c->build_dir, c->variant, arch);
    gate_node(c, arch, port);
    static struct command k;

    switch (fault) {
    case POWER_CUT:
        return power_cuts(c, host, dir, stamp, reset);
    case NO_GATE: {
        const char *from = fmt("from=%s", without_gate(dir));
        STATUS("slot=a");
        start(c, &k, host,
              (const char *const[]){"update", "test", "--stage", "tries=1", from, nullptr});
        if (finish(&k) == 0 || !strstr(k.out, "lacks bin/gate")) {
            fprintf(stderr, "%s\n", k.out);
            return "vx sent a boot image without gate";
        }
        setenv("VX_FORCE_REMOTE_SET", "1", 1);
        // The whole of `update`: nothing answers until the trial's deadline
        // resets the machine, and vx says that the node fell back.
        const char *failed =
            expect(c, host, (const char *const[]){"update", "test", "tries=1", from, nullptr}, 1,
                   "fell back");
        unsetenv("VX_FORCE_REMOTE_SET");
        if (failed)
            return failed;
        STATUS("state=failed");
        HAS("slot=a");
        return nullptr;
    }
    case LATE_PANIC:
        STATUS("state=failed");
        HAS("slot=a");
        HAS("trial=0");
        // What killed the trial is read over the session (platform §4.2).
        RUN(host, 0, "test.panic: driven", "panic-record", "test");
        return nullptr;
    case NIC_HANGS:
        STATUS("build=");
        RUN(host, 0, "done", "trust", "test",
            "0000000000000000000000000000000000000000000000000000000000000001", "terminal", "go");
        if (!log_until(c, host, "faultcheck: the card is back"))
            return "the card did not come back";
        STATUS("build=");
        RUN(host, 3, "leaving with 3", "run", "test", program, "exit", "3");
        return nullptr;
    case NIC_REFUSES:
    case NIC_STUCK: {
        STATUS("warm 0");
        RUN(host, 0, "done", "trust", "test",
            "0000000000000000000000000000000000000000000000000000000000000001", "terminal", "go");
        if (!log_until(c, host, "faultcheck: the card will refuse"))
            return "the card was not told to refuse";
        start(c, &k, host,
              (const char *const[]){"warmboot", "test", fmt("kernel=%s/kernel.elf", dir),
                                    fmt("bootfs=%s/bootfs.img", dir), nullptr});
        int ended = finish(&k);
        printf("%s", k.out);
        if (fault == NIC_REFUSES) {
            if (ended || !strstr(k.out, "confirmed"))
                return "the warm boot did not go through";
            STATUS("warm 1");
        } else {
            if (!ended || !strstr(k.out, "did not come back"))
                return "the warm boot was not refused";
            STATUS("warm 0");
            HAS("slot=a");
        }
        return nullptr;
    }
    case LINK_DROPS: {
        STATUS("slot=a");
        const char *failure = drop_push(c, arch, host, monitor);
        return failure ? failure : drop_commit(c, arch, host, monitor, dir, stamp, reset);
    }
    case NO_DISK:
        STATUS("build=");
        if (strstr(status, "running="))
            return "there is an ESP service: this was to be a node without one";
        RUN(host, 3, "leaving with 3", "run", "test", program, "exit", "3");
        return nullptr;
    case NO_FAULT:
        break;
    }
    return "no such fault";
}
