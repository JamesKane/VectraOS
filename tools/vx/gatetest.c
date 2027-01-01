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

void gate_files(struct config *c, const char *arch, struct image_file *files, size_t count)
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

// Reads until the output has `want` (or, with none, ends). False: the time ran
// out, or it ended without it.
static bool follow(struct command *k, const char *want, unsigned seconds)
{
    uint64_t until = now_ns() + seconds * GC_SECOND;
    for (;;) {
        if (want && strstr(k->out, want))
            return true;
        uint64_t t = now_ns();
        if (t >= until)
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
static int finish(struct command *k, unsigned seconds)
{
    bool ended = follow(k, nullptr, seconds);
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
    int got = finish(&k, 60);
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
// happens in time. A reset is a close.
static ssize_t take(int s, uint8_t *out, size_t size, size_t want, unsigned seconds)
{
    uint64_t until = now_ns() + seconds * GC_SECOND;
    size_t n = 0;
    while (n < want) {
        if (now_ns() >= until)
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
    ssize_t n = put(s, m1, sizeof m1) ? take(s, got, sizeof got, sizeof got, 20) : -1;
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
    ssize_t n = put(s, m1, sizeof m1) ? take(s, got, sizeof got, sizeof got, 20) : -1;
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
    ssize_t r =
        put(s, m1, sizeof m1) ? take(s, got, sizeof got, GW_PREFIX + NOISE_MESSAGE2, 20) : -1;
    const uint8_t *at = got;
    size_t left = r > 0 ? (size_t)r : 0;
    if (gc_input(&g, &at, &left, &item) != GC_OPEN) {
        close(s);
        return "no message 2 for a listed key";
    }
    length = gc_send(&g, GW_REQUEST, body, body_length, record, sizeof record, now_ns());
    bool replied = false;
    if (length && put(s, record, length)) {
        r = take(s, got, sizeof got, sizeof got, 20); // to its end
        at = got;
        left = r > 0 ? (size_t)r : 0;
        replied = gc_input(&g, &at, &left, &item) == GC_REPLY && !item.status;
    }
    close(s);
    if (!replied)
        return "a status by hand was not answered";

    s = dial(port);
    r = put(s, m1, sizeof m1) ? take(s, got, sizeof got, GW_PREFIX + NOISE_MESSAGE2, 20) : -1;
    bool second = r == GW_PREFIX + NOISE_MESSAGE2 && put(s, record, length);
    ssize_t after = second ? take(s, got, sizeof got, sizeof got, 20) : -1;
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
    ssize_t r =
        put(s, m1, sizeof m1) ? take(s, got, sizeof got, GW_PREFIX + NOISE_MESSAGE2, 20) : -1;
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
    for (int i = 0; i < OPEN; i++) {
        s[i] = dial(port);
        usleep(200000); // in order
    }
    const char *failure = nullptr;
    for (int i = 0; i < OPEN - KEPT && !failure; i++) {
        if (take(s[i], &byte, 1, 1, 5) != 0)
            failure = "the oldest of one source was not dropped";
    }
    struct pollfd p = {.fd = s[OPEN - 1], .events = POLLIN};
    if (!failure && poll(&p, 1, 1000) > 0)
        failure = "a connection within the bound was closed early";
    for (int i = OPEN - KEPT; i < OPEN && !failure; i++) {
        if (take(s[i], &byte, 1, 1, 20) != 0)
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
    bool seen = follow(&log, "gate: listening", 30) && strstr(log.out, "seq=");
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
    if (!follow(&watching, "seq=", 30))
        return "the second key's log did not start";
    RUN(host, 0, "done", "untrust", "test", hex);
    if (finish(&watching, 30) != 1)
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
static const char *status_until(struct config *c, const char *home, const char *want,
                                unsigned seconds)
{
    static struct command k;
    uint64_t until = now_ns() + seconds * GC_SECOND;
    do {
        start(c, &k, home, (const char *const[]){"status", "test", nullptr});
        if (!finish(&k, 20) && strstr(k.out, want))
            return k.out;
        usleep(500000);
    } while (now_ns() < until);
    fprintf(stderr, "vx: update: status never said \"%s\"; last:\n%s\n", want, k.out);
    return nullptr;
}

#define STATUS(want, seconds)                                                                      \
    do {                                                                                           \
        if (!(status = status_until(c, host, want, seconds)))                                      \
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

    STATUS("slot=a", 60);
    HAS("trial=0");
    HAS("running=a");
    if (strstr(status, build))
        return "the update is the build that runs: nothing would be shown";

    RUN(host, 0, "staged", "update", "test", falls_back ? "tries=1" : "tries=3", from);
    STATUS("slot-b manifest=ok", 30);
    HAS("state=trial");
    HAS("slot=a");
    // What is staged is not yet what runs.
    RUN(host, 1, "stamp: the running build is", "commit", "test", commit);

    RUN(host, 0, "ok", "reboot", "test");
    STATUS("slot=b", 90);
    HAS("trial=1");
    HAS("confirmed=0");
    HAS(build);

    if (!falls_back) {
        RUN(host, 0, "ok", "commit", "test", commit);
        STATUS("state=committed", 30);
        HAS("confirmed=1");
        // A commit that holds: the next boot is it, and no trial. A trust list
        // written now is on the disk.
        RUN(host, 0, "done", "trust", "test", hex, "terminal", "kept");
        RUN(host, 0, "ok", "reboot", "test");
        STATUS("trial=0", 90);
        HAS("slot=b");
        HAS("trust=2");
        HAS(build);
    } else {
        // On trial nothing that both slots read is written.
        RUN(host, 0, "in memory only", "trust", "test", hex, "terminal", "lost");
        RUN(host, 1, "trialRunning", "update", "test", from);
        // Not committed, and one try: the next boot is the old one.
        RUN(host, 0, "ok", "reboot", "test");
        STATUS("slot=a", 90);
        HAS("state=failed");
        HAS("trust=1");
    }
    return nullptr;
}
