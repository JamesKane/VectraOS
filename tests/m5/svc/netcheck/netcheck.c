// SPDX-License-Identifier: BSD-2-Clause
// A client of net in the boot test (M5; services §3.1). QEMU's user network
// gives the address; 10.0.2.100!7 is its echo (vx boot's guestfwd), and vx
// connects from the host to port 7 here (hostfwd).
#include <node/client.h>
#include <ns/ns.h>
#include <rt/format.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define SECOND UINT64_C(1000000000)
#define ECHO "10.0.2.100!7"

static uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("netcheck: line %d failed", __LINE__);                                        \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static void verdict(const char *name)
{
    static uint32_t before;
    vx_print("vx-check: m5.net.%s %s", name, failures == before ? "pass" : "fail");
    before = failures;
}

static void nap(uint64_t ms)
{
    struct handle never = {};
    uint64_t bits;
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = support->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    ticks = (uint64_t)high << 32 | low;
#endif
    uint64_t now = ticks / hz * SECOND + ticks % hz * SECOND / hz;
    if (vx_signal_create(&never) == VX_OK)
        vx_signal_wait(never, 1, now + ms * 1000000, 0, &bits);
    vx_close(&never);
}

static bool contains(const char *text, const char *want)
{
    size_t n = strlen(want);
    for (; *text; text++) {
        size_t i = 0;
        while (i < n && text[i] == want[i])
            i++;
        if (i == n)
            return true;
    }
    return false;
}

// A file read once from its start into a string.
static bool text_of(struct ns *ns, const char *path, char *out, size_t size)
{
    size_t got = 0;
    int32_t result = ns_read_file(ns, path, out, size - 1, &got);
    out[result ? 0 : got] = '\0';
    return !result;
}

static bool wait_text(struct ns *ns, const char *path, const char *want)
{
    static char text[512];
    for (unsigned tries = 0; tries < 400; tries++, nap(50)) {
        if (text_of(ns, path, text, sizeof text) && contains(text, want))
            return true;
    }
    vx_print("netcheck: %s never said '%s': %s", path, want, text);
    return false;
}

// ---- a conversation ----

struct conv {
    struct ns_file *owner; // the clone or listen open
    struct ns_file *ctl, *data;
    unsigned n;
};

static struct ns_file *open_in(struct ns *ns, unsigned n, const char *name)
{
    char path[64];
    size_t length = vx_snprintf(path, sizeof path, "/net/tcp/%u/%s", n, name);
    path[length] = '\0';
    struct ns_file *f = nullptr;
    int32_t e = ns_open(ns, path, &f);
    if (e)
        vx_print("netcheck: open %s: %d", path, e);
    return e ? nullptr : f;
}

// Opens path and reads the number it gives: a new conversation.
static bool made(struct ns *ns, const char *path, struct conv *c)
{
    char text[16] = {};
    uint32_t got = 0;
    *c = (struct conv){};
    if (ns_open(ns, path, &c->owner) ||
        ns_read(c->owner, 0, text, sizeof text - 1, NODE_IO_FLAGS_WAIT, &got) || !got)
        return false;
    for (unsigned i = 0; i < got && text[i] >= '0' && text[i] <= '9'; i++)
        c->n = c->n * 10 + (unsigned)(text[i] - '0');
    c->ctl = open_in(ns, c->n, "ctl");
    c->data = open_in(ns, c->n, "data");
    return c->ctl && c->data;
}

static void drop(struct conv *c)
{
    if (c->data)
        ns_close(c->data);
    if (c->ctl)
        ns_close(c->ctl);
    if (c->owner)
        ns_close(c->owner);
    *c = (struct conv){};
}

// A held write of one command.
static int32_t command(struct conv *c, const char *line)
{
    uint32_t written = 0;
    return ns_write(c->ctl, 0, line, (uint32_t)strlen(line), NODE_IO_FLAGS_WAIT, &written);
}

static bool field(struct ns *ns, const struct conv *c, const char *name, const char *want)
{
    char path[64], text[128];
    size_t length = vx_snprintf(path, sizeof path, "/net/tcp/%u/%s", c->n, name);
    path[length] = '\0';
    struct ns_file *f;
    uint32_t got = 0;
    if (ns_open(ns, path, &f))
        return false;
    int32_t e = ns_read(f, 0, text, sizeof text - 1, 0, &got);
    ns_close(f);
    text[e ? 0 : got] = '\0';
    if (!e && contains(text, want))
        return true;
    vx_print("netcheck: %s is '%s' (%d)", path, text, e);
    return false;
}

static uint8_t pattern(uint64_t i)
{
    return (uint8_t)(i * 31 + (i >> 8) + (i >> 16));
}

static bool write_all(struct conv *c, const uint8_t *data, uint32_t size)
{
    while (size) {
        uint32_t n = 0;
        if (ns_write(c->data, 0, data, size, NODE_IO_FLAGS_WAIT, &n) || !n)
            return false;
        data += n;
        size -= n;
    }
    return true;
}

// Reads the bytes of the pattern from *at up to `until`.
static bool read_pattern(struct conv *c, uint64_t *at, uint64_t until)
{
    static uint8_t in[8192];
    while (*at < until) {
        uint32_t want = until - *at < sizeof in ? (uint32_t)(until - *at) : sizeof in;
        uint32_t got = 0;
        if (ns_read(c->data, 0, in, want, NODE_IO_FLAGS_WAIT, &got) || !got)
            return false;
        for (uint32_t i = 0; i < got; i++) {
            if (in[i] != pattern(*at + i))
                return false;
        }
        *at += got;
    }
    return true;
}

static void echo(struct ns *ns)
{
    struct conv c;
    EXPECT(made(ns, "/net/tcp/clone", &c));
    if (!c.ctl)
        return;
    EXPECT(field(ns, &c, "status", "Idle"));
    EXPECT(command(&c, "connect " ECHO) == 0);
    EXPECT(field(ns, &c, "status", "Established"));
    EXPECT(field(ns, &c, "local", "10.0.2.15!"));
    EXPECT(field(ns, &c, "remote", ECHO));
    EXPECT(command(&c, "connect " ECHO) == NODE_ERROR_EXISTS);
    EXPECT(command(&c, "keepalive") == NODE_ERROR_UNSUPPORTED);

    // Both ways, a piece at a time.
    static uint8_t out[4096];
    uint64_t sent = 0, received = 0;
    for (unsigned k = 0; k < 24; k++) {
        for (uint32_t i = 0; i < sizeof out; i++)
            out[i] = pattern(sent + i);
        EXPECT(write_all(&c, out, sizeof out));
        sent += sizeof out;
        EXPECT(read_pattern(&c, &received, sent));
        if (failures)
            break;
    }
    // Flow control: writing without reading fills every buffer on the way
    // there and back, and then the write has no room.
    bool full = false;
    while (!full && sent < (16u << 20) && !failures) {
        for (uint32_t i = 0; i < sizeof out; i++)
            out[i] = pattern(sent + i);
        uint32_t n = 0;
        int32_t e = ns_write(c.data, 0, out, sizeof out, 0, &n);
        if (e == NODE_ERROR_WOULD_BLOCK) {
            // Not full for good until it stays so.
            nap(200);
            e = ns_write(c.data, 0, out, sizeof out, 0, &n);
            full = e == NODE_ERROR_WOULD_BLOCK;
        }
        EXPECT(!e || e == NODE_ERROR_WOULD_BLOCK);
        sent += e ? 0 : n;
    }
    vx_print("netcheck: %llu bytes before a write had to wait", (unsigned long long)sent);
    EXPECT(full);
    EXPECT(read_pattern(&c, &received, sent));
    // Our FIN ends the echo, and its FIN ends the reading.
    EXPECT(command(&c, "close") == 0);
    uint32_t got = 1;
    uint8_t one;
    EXPECT(ns_read(c.data, 0, &one, 1, NODE_IO_FLAGS_WAIT, &got) == 0 && got == 0);
    drop(&c);
    verdict("connect");
}

static void refused(struct ns *ns)
{
    // A closed port of the host's, then an address nobody answers ARP for.
    static const char *const targets[] = {"connect 10.0.2.2!1", "connect 10.0.2.99!7"};
    for (unsigned i = 0; i < 2; i++) {
        struct conv c;
        EXPECT(made(ns, "/net/tcp/clone", &c));
        if (!c.ctl)
            continue;
        EXPECT(command(&c, targets[i]) == NODE_ERROR_IO);
        EXPECT(field(ns, &c, "status", "Closed"));
        EXPECT(field(ns, &c, "err", i ? "unreachable" : "re"));
        uint8_t one = 0;
        uint32_t n = 0;
        EXPECT(ns_write(c.data, 0, &one, 1, 0, &n) == NODE_ERROR_IO);
        drop(&c);
    }
    verdict("refused");
}

// A connect held for an answer that is long in coming is aborted by a second
// write to ctl, which is taken as a command of its own.
static void hangup(struct ns *ns)
{
    struct conv c;
    EXPECT(made(ns, "/net/tcp/clone", &c));
    struct wire_client *client = nullptr;
    uint32_t fid = 0;
    if (!c.ctl || ns_file_session(c.ctl, &client, &fid))
        return;
    static struct node_builder b;
    static uint8_t data[WIRE_MAX] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    static const char line[] = "connect 10.0.2.98!7";
    node_build(&b);
    node_build_write(&b, fid, 0, line, sizeof line - 1, NODE_IO_FLAGS_WAIT);
    struct wire_call call = {};
    EXPECT(node_build_start(&b, client, 0, &call) == 0);
    nap(100);
    const struct node_batch_reply *out = nullptr;
    EXPECT(node_batch_finish(client, &call, &reply, &out) == -(int32_t)VX_WOULD_BLOCK);
    EXPECT(field(ns, &c, "status", "Syn_sent"));
    EXPECT(command(&c, "hangup") == 0);
    int32_t result;
    for (unsigned tries = 0;
         (result = node_batch_finish(client, &call, &reply, &out)) == -(int32_t)VX_WOULD_BLOCK &&
         tries < 100;
         tries++)
        nap(10);
    EXPECT(!result && out && out->failure && out->failure->code == NODE_ERROR_IO);
    wire_message_release(&reply);
    EXPECT(field(ns, &c, "status", "Closed"));
    EXPECT(field(ns, &c, "err", "hung up"));
    drop(&c);
    verdict("hangup");
}

// The card's driver is restarted under a connection: net opens its port again,
// and the connection goes on.
static void card(struct ns *ns)
{
    struct conv c;
    EXPECT(made(ns, "/net/tcp/clone", &c));
    if (!c.ctl)
        return;
    EXPECT(command(&c, "connect " ECHO) == 0);
    static uint8_t out[512];
    for (uint32_t i = 0; i < sizeof out; i++)
        out[i] = pattern(i);
    uint64_t at = 0;
    EXPECT(write_all(&c, out, sizeof out) && read_pattern(&c, &at, sizeof out));
    EXPECT(ns_write_file(ns, "/svc/devmgr/ctl", "restart net0", 12) == 0);
    EXPECT(wait_text(ns, "/net/ipifc/0/status", "link=down"));
    EXPECT(wait_text(ns, "/net/ipifc/0/status", "link=up"));
    for (uint32_t i = 0; i < sizeof out; i++)
        out[i] = pattern(sizeof out + i);
    EXPECT(write_all(&c, out, sizeof out) && read_pattern(&c, &at, 2 * sizeof out));
    drop(&c);
    verdict("card");
}

// Another session, with the same badge: a conversation's number opens nothing.
static void isolation(struct ns *ns)
{
    struct conv c;
    EXPECT(made(ns, "/net/tcp/clone", &c));
    static struct ns_member member[16];
    uint32_t members = ns_members(ns, member, 16);
    struct ns *other = ns_new(&(struct ns_config){.self = vx_self()});
    struct handle service = {};
    for (uint32_t i = 0; i < members && i < 16; i++) {
        if (!strcmp(member[i].path, "/net"))
            EXPECT(vx_duplicate(member[i].service, VX_R_GRANT | VX_R_INSPECT | VX_R_BADGE_CALL,
                                &service) == VX_OK);
    }
    EXPECT(other && service.value && ns_mount(other, service, "", "/net", NS_REPLACE, 0) == 0);
    if (!c.ctl || !other)
        return;
    struct ns_file *f;
    uint32_t n = 0;
    char text[64];
    if ((f = open_in(other, c.n, "data"))) {
        EXPECT(ns_read(f, 0, text, sizeof text, 0, &n) == NODE_ERROR_DENIED);
        EXPECT(ns_write(f, 0, "x", 1, 0, &n) == NODE_ERROR_DENIED);
        ns_close(f);
    } else {
        EXPECT(!"walked");
    }
    if ((f = open_in(other, c.n, "ctl"))) {
        EXPECT(ns_write(f, 0, "hangup", 6, 0, &n) == NODE_ERROR_DENIED);
        ns_close(f);
    }
    if ((f = open_in(other, c.n, "status"))) {
        EXPECT(ns_read(f, 0, text, sizeof text, 0, &n) == NODE_ERROR_DENIED);
        ns_close(f);
    }
    ns_free(other);
    // The conversation goes with its open.
    unsigned was = c.n;
    drop(&c);
    struct ns_stat s;
    char path[32];
    size_t length = vx_snprintf(path, sizeof path, "/net/tcp/%u", was);
    path[length] = '\0';
    EXPECT(ns_stat(ns, path, &s) == NODE_ERROR_NOT_FOUND);
    verdict("isolation");
}

// Echoes what the host sends until its FIN.
static void listen(struct ns *ns)
{
    struct conv l, c;
    EXPECT(made(ns, "/net/tcp/clone", &l));
    if (!l.ctl)
        return;
    // The grant is for port 7, and for dialling 10.0.2.* alone.
    EXPECT(command(&l, "announce *!8") == NODE_ERROR_DENIED);
    EXPECT(command(&l, "connect 10.0.3.1!80") == NODE_ERROR_DENIED);
    EXPECT(command(&l, "announce *!7") == 0);
    EXPECT(field(ns, &l, "status", "Listen"));
    vx_print("netcheck: listening");
    char path[64];
    size_t length = vx_snprintf(path, sizeof path, "/net/tcp/%u/listen", l.n);
    path[length] = '\0';
    EXPECT(made(ns, path, &c));
    if (!c.data) {
        drop(&l);
        return;
    }
    EXPECT(field(ns, &c, "status", "Established"));
    EXPECT(field(ns, &c, "local", "10.0.2.15!7"));
    static uint8_t data[8192];
    uint64_t total = 0;
    for (;;) {
        uint32_t got = 0;
        int32_t e = ns_read(c.data, 0, data, sizeof data, NODE_IO_FLAGS_WAIT, &got);
        EXPECT(!e);
        if (e || !got)
            break;
        bool same = true;
        for (uint32_t i = 0; i < got; i++)
            same &= data[i] == pattern(total + i);
        EXPECT(same);
        total += got;
        EXPECT(write_all(&c, data, got));
        if (failures)
            break;
    }
    vx_print("netcheck: echoed %llu bytes", (unsigned long long)total);
    EXPECT(total == 262144);
    // Closing the open with the data just written: it still arrives.
    drop(&c);
    drop(&l);
    verdict("listen");
}

// net is killed: it comes back, asks again, and serves; what was open is not.
static void restart(struct ns *ns)
{
    struct conv c;
    EXPECT(made(ns, "/net/tcp/clone", &c));
    EXPECT(ns_write_file(ns, "/svc/launcher/ctl", "kill net", 8) == 0);
    EXPECT(wait_text(ns, "/svc/launcher/status", "net running restarts 1"));
    uint8_t one;
    uint32_t n = 0;
    if (c.data)
        EXPECT(ns_read(c.data, 0, &one, 1, 0, &n) != 0);
    drop(&c);
    EXPECT(wait_text(ns, "/net/ipifc/0/status", "addr=10.0.2.15"));
    EXPECT(made(ns, "/net/tcp/clone", &c));
    if (!c.ctl)
        return;
    EXPECT(command(&c, "connect " ECHO) == 0);
    static uint8_t out[512];
    for (uint32_t i = 0; i < sizeof out; i++)
        out[i] = pattern(i);
    uint64_t at = 0;
    EXPECT(write_all(&c, out, sizeof out) && read_pattern(&c, &at, sizeof out));
    drop(&c);
    verdict("restart");
}

int vx_main(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    EXPECT(wait_text(ns, "/net/ipifc/0/status", "dhcp=bound addr=10.0.2.15 prefix=24"));
    verdict("dhcp");
    if (!failures) {
        echo(ns);
        refused(ns);
        hangup(ns);
        isolation(ns);
        listen(ns);
        card(ns);
        restart(ns);
    }
    return failures ? 1 : 0;
}
