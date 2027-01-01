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

static struct ns_file *open_of(struct ns *ns, const char *proto, unsigned n, const char *name)
{
    char path[64];
    size_t length = vx_snprintf(path, sizeof path, "/net/%s/%u/%s", proto, n, name);
    path[length] = '\0';
    struct ns_file *f = nullptr;
    int32_t e = ns_open(ns, path, &f);
    if (e)
        vx_print("netcheck: open %s: %d", path, e);
    return e ? nullptr : f;
}

static struct ns_file *open_in(struct ns *ns, unsigned n, const char *name)
{
    return open_of(ns, "tcp", n, name);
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
    const char *proto = contains(path, "/udp/") ? "udp" : "tcp";
    c->ctl = open_of(ns, proto, c->n, "ctl");
    c->data = open_of(ns, proto, c->n, "data");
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
    // Keep-alive on a short interval: the connection outlasts several, since the
    // host answers the probes.
    EXPECT(command(&c, "ttl 3") == NODE_ERROR_UNSUPPORTED);
    EXPECT(command(&c, "keepalive 5") == NODE_ERROR_INVALID);
    EXPECT(command(&c, "keepalive") == 0);
    EXPECT(command(&c, "keepalive 100") == 0);
    nap(700);
    EXPECT(field(ns, &c, "status", "Established"));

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
        // The first member is net: ndb mounts after it.
        if (!strcmp(member[i].path, "/net") && !service.value)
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

// ---- IPv6, UDP, loopback and the names ----

// The host's ports (vx boot's netpeer): TCP over IPv6, and UDP.
static unsigned host_tcp6, host_udp;

static bool ports(struct ns *ns)
{
    char text[64];
    if (!text_of(ns, "/etc/test/netports", text, sizeof text))
        return false;
    const char *p = text;
    unsigned *out[] = {&host_tcp6, &host_udp};
    for (unsigned i = 0; i < 2; i++) {
        while (*p == ' ')
            p++;
        for (*out[i] = 0; *p >= '0' && *p <= '9'; p++)
            *out[i] = *out[i] * 10 + (unsigned)(*p - '0');
    }
    return host_tcp6 && host_udp;
}

static int32_t commandf(struct conv *c, const char *verb, const char *address, unsigned port)
{
    char line[96];
    size_t n = vx_snprintf(line, sizeof line, "%s %s!%u", verb, address, port);
    line[n] = '\0';
    return command(c, line);
}

// The card's settings (node file `net`), SLAAC from the user network's router,
// and TCP over IPv6 out to the host.
static void six(struct ns *ns)
{
    EXPECT(wait_text(ns, "/net/ipifc/0/status", "addr6=fe80::"));
    EXPECT(wait_text(ns, "/net/ipifc/0/status", "addr6=fec0::"));
    EXPECT(wait_text(ns, "/net/ipifc/0/status", "gateway6=fe80::2"));
    EXPECT(wait_text(ns, "/net/ipifc/0/status", "addr6=fd00:7665::15/64"));
    verdict("settings");
    // Settings and tables are for those granted the words; we are not.
    EXPECT(ns_write_file(ns, "/net/ipifc/0/ctl", "dhcp", 4) == NODE_ERROR_DENIED);
    char text[256];
    EXPECT(text_of(ns, "/net/ndp", text, sizeof text) && !text[0]);
    EXPECT(text_of(ns, "/net/ipifc/0/local", text, sizeof text) && contains(text, "::1\n"));

    struct conv c;
    EXPECT(made(ns, "/net/tcp/clone", &c));
    if (!c.ctl)
        return;
    EXPECT(commandf(&c, "connect", "fec0::2", host_tcp6) == 0);
    EXPECT(field(ns, &c, "status", "Established"));
    EXPECT(field(ns, &c, "local", "fec0::"));
    EXPECT(field(ns, &c, "remote", "fec0::2!"));
    static uint8_t out[4096];
    uint64_t sent = 0, received = 0;
    for (unsigned k = 0; k < 48 && !failures; k++) {
        for (uint32_t i = 0; i < sizeof out; i++)
            out[i] = pattern(sent + i);
        EXPECT(write_all(&c, out, sizeof out));
        sent += sizeof out;
        EXPECT(read_pattern(&c, &received, sent));
    }
    drop(&c);
    verdict("tcp6");
}

// One datagram each way.
static bool ping(struct conv *c, const char *word)
{
    uint32_t n = 0, size = (uint32_t)strlen(word);
    char back[64] = {};
    return !ns_write(c->data, 0, word, size, NODE_IO_FLAGS_WAIT, &n) && n == size &&
           !ns_read(c->data, 0, back, sizeof back, NODE_IO_FLAGS_WAIT, &n) && n == size &&
           !memcmp(back, word, size);
}

static void datagrams(struct ns *ns)
{
    static const char *const host[] = {"10.0.2.2", "fec0::2"};
    for (unsigned i = 0; i < 2; i++) {
        struct conv c;
        EXPECT(made(ns, "/net/udp/clone", &c));
        if (!c.ctl)
            return;
        EXPECT(commandf(&c, "connect", host[i], host_udp) == 0);
        EXPECT(ping(&c, "one") && ping(&c, "a second datagram"));
        // Longer than one frame carries: refused, not cut.
        static uint8_t big[2000];
        uint32_t n = 0;
        EXPECT(ns_write(c.data, 0, big, sizeof big, 0, &n) == NODE_ERROR_INVALID);
        EXPECT(command(&c, "close") == NODE_ERROR_UNSUPPORTED);
        drop(&c);
    }
    verdict("udp");
}

// A UDP server and a client of it in one program, over ::1; and TCP to our own
// link-local address.
static void loopback(struct ns *ns)
{
    struct conv l, c, called;
    EXPECT(made(ns, "/net/udp/clone", &l));
    EXPECT(made(ns, "/net/udp/clone", &c));
    if (!l.ctl || !c.ctl)
        return;
    EXPECT(command(&l, "announce *!9") == 0);
    EXPECT(command(&c, "connect ::1!9") == 0);
    uint32_t n = 0;
    EXPECT(!ns_write(c.data, 0, "hello", 5, 0, &n) && n == 5);
    char path[64], text[32] = {};
    size_t length = vx_snprintf(path, sizeof path, "/net/udp/%u/listen", l.n);
    path[length] = '\0';
    EXPECT(made(ns, path, &called));
    if (called.data) {
        EXPECT(!ns_read(called.data, 0, text, sizeof text, NODE_IO_FLAGS_WAIT, &n) && n == 5);
        EXPECT(!ns_write(called.data, 0, "back", 4, 0, &n));
        EXPECT(!ns_read(c.data, 0, text, sizeof text, NODE_IO_FLAGS_WAIT, &n) && n == 4);
        drop(&called);
    }
    drop(&c);
    drop(&l);

    static char status[512];
    EXPECT(text_of(ns, "/net/ipifc/0/status", status, sizeof status));
    char own[64] = {};
    for (const char *p = status; *p; p++) {
        if (!memcmp(p, "addr6=fe80::", 12)) {
            size_t i = 0;
            for (p += 6; *p && *p != '/' && i < sizeof own - 1; p++)
                own[i++] = *p;
            break;
        }
    }
    EXPECT(made(ns, "/net/tcp/clone", &l));
    EXPECT(made(ns, "/net/tcp/clone", &c));
    if (!l.ctl || !c.ctl)
        return;
    EXPECT(command(&l, "announce *!9") == 0);
    EXPECT(commandf(&c, "connect", own, 9) == 0);
    length = vx_snprintf(path, sizeof path, "/net/tcp/%u/listen", l.n);
    path[length] = '\0';
    EXPECT(made(ns, path, &called));
    if (called.data) {
        EXPECT(field(ns, &called, "remote", own));
        EXPECT(write_all(&c, (const uint8_t *)"six", 3));
        EXPECT(!ns_read(called.data, 0, text, sizeof text, NODE_IO_FLAGS_WAIT, &n) && n == 3);
        drop(&called);
    }
    drop(&c);
    drop(&l);
    verdict("loopback");
}

// ---- a DNS server for ndb to ask, on this machine ----

// The reply to a query, with the question echoed: A 192.0.2.7 and AAAA
// 2001:db8::7 for any name but no.test (no such name). Over UDP, big.test is
// truncated.
static size_t dns_answer(const uint8_t *q, size_t n, uint8_t *r, bool udp)
{
    size_t end = 12;
    while (end < n && q[end])
        end += 1u + q[end];
    if (end + 5 > n)
        return 0;
    end += 5;
    memcpy(r, q, end);
    uint16_t type = (uint16_t)(q[end - 4] << 8 | q[end - 3]);
    bool none = !memcmp(q + 12, "\002no\004test", 8), big = !memcmp(q + 12, "\003big\004test", 9);
    r[2] = (uint8_t)(0x81 | (udp && big ? 2 : 0));
    r[3] = (uint8_t)(0x80 | (none ? 3 : 0));
    r[6] = r[7] = r[8] = r[9] = r[10] = r[11] = 0;
    if (none || (udp && big) || (type != 1 && type != 28))
        return end;
    r[7] = 1;
    static const uint8_t four[4] = {192, 0, 2, 7};
    static const uint8_t sixteen[16] = {0x20, 0x01, 0x0d, 0xb8, [15] = 7};
    uint8_t *a = r + end;
    const uint8_t fixed[] = {
        0xc0, 12, 0, (uint8_t)type, 0, 1, 0, 0, 0, 60, 0, (uint8_t)(type == 1 ? 4 : 16)};
    memcpy(a, fixed, sizeof fixed);
    memcpy(a + sizeof fixed, type == 1 ? four : sixteen, type == 1 ? 4 : 16);
    return end + sizeof fixed + (type == 1 ? 4 : 16);
}

static struct conv server_udp, server_tcp;

// Takes one call on the announced conversation and answers the query in it.
static void serve_one(struct ns *ns, bool udp)
{
    struct conv *l = udp ? &server_udp : &server_tcp, called;
    char path[64];
    size_t length = vx_snprintf(path, sizeof path, "/net/%s/%u/listen", udp ? "udp" : "tcp", l->n);
    path[length] = '\0';
    EXPECT(made(ns, path, &called));
    if (!called.data)
        return;
    static uint8_t q[600], r[700];
    uint32_t n = 0, w = 0;
    EXPECT(!ns_read(called.data, 0, q, sizeof q, NODE_IO_FLAGS_WAIT, &n) && n > 14);
    size_t skip = udp ? 0 : 2;
    size_t size = n > skip ? dns_answer(q + skip, n - skip, r + skip, udp) : 0;
    EXPECT(size);
    if (!udp) {
        r[0] = (uint8_t)(size >> 8);
        r[1] = (uint8_t)size;
    }
    EXPECT(!ns_write(called.data, 0, r, (uint32_t)(size + skip), NODE_IO_FLAGS_WAIT, &w));
    drop(&called);
}

// One request of cs or dns, answering the queries it makes of us, and its answer.
static int32_t ask(struct ns *ns, const char *file, const char *request, unsigned queries,
                   bool then_tcp, char *out, size_t size)
{
    struct ns_file *f;
    out[0] = '\0';
    int32_t e = ns_open(ns, file, &f);
    if (e)
        return e;
    uint32_t n = 0;
    e = ns_write(f, 0, request, (uint32_t)strlen(request), 0, &n);
    for (unsigned i = 0; !e && i < queries; i++)
        serve_one(ns, true);
    if (!e && then_tcp)
        serve_one(ns, false);
    if (!e) {
        e = ns_read(f, 0, out, (uint32_t)size - 1, NODE_IO_FLAGS_WAIT, &n);
        out[e ? 0 : n] = '\0';
    }
    ns_close(f);
    return e;
}

static bool is(const char *got, const char *want)
{
    if (!strcmp(got, want))
        return true;
    vx_print("netcheck: got '%s', not '%s'", got, want);
    return false;
}

static void names(struct ns *ns)
{
    EXPECT(made(ns, "/net/udp/clone", &server_udp));
    EXPECT(made(ns, "/net/tcp/clone", &server_tcp));
    if (!server_udp.ctl || !server_tcp.ctl)
        return;
    EXPECT(command(&server_udp, "announce 127.0.0.1!53") == 0);
    EXPECT(command(&server_tcp, "announce 127.0.0.1!53") == 0);
    static char out[512];
    // The database alone.
    EXPECT(!ask(ns, "/net/cs", "net!localhost!http", 0, false, out, sizeof out));
    EXPECT(is(out, "tcp/clone ::1!80\ntcp/clone 127.0.0.1!80\n"));
    EXPECT(!ask(ns, "/net/cs", "tcp!10.0.2.2!echo", 0, false, out, sizeof out));
    EXPECT(is(out, "tcp/clone 10.0.2.2!7\n"));
    EXPECT(!ask(ns, "/net/cs", "udp!*!domain", 0, false, out, sizeof out));
    EXPECT(is(out, "udp/clone *!53\n"));
    EXPECT(ask(ns, "/net/cs", "tcp!localhost!nosuch", 0, false, out, sizeof out) ==
           NODE_ERROR_NOT_FOUND);
    EXPECT(ask(ns, "/net/cs", "tcp!localhost", 0, false, out, sizeof out) == NODE_ERROR_INVALID);
    verdict("cs");
    // Asking a server: the database's for our network (the scenario's), which is
    // us. IPv6 first, there being a way out.
    EXPECT(!ask(ns, "/net/cs", "net!host.test!http", 2, false, out, sizeof out));
    EXPECT(is(out, "tcp/clone 2001:db8::7!80\ntcp/clone 192.0.2.7!80\n"));
    EXPECT(!ask(ns, "/net/dns", "Host.Test ip", 0, false, out, sizeof out)); // cached
    EXPECT(is(out, "host.test ip 192.0.2.7\n"));
    EXPECT(!ask(ns, "/net/dns", "other.test ipv6", 1, false, out, sizeof out));
    EXPECT(is(out, "other.test ipv6 2001:db8::7\n"));
    EXPECT(ask(ns, "/net/dns", "no.test ip", 1, false, out, sizeof out) == NODE_ERROR_NOT_FOUND);
    // Truncated: again over TCP.
    EXPECT(!ask(ns, "/net/dns", "big.test ip", 1, true, out, sizeof out));
    EXPECT(is(out, "big.test ip 192.0.2.7\n"));
    // refresh forgets the cache: it is asked again.
    EXPECT(!ask(ns, "/net/cs", "refresh", 0, false, out, sizeof out));
    EXPECT(!ask(ns, "/net/dns", "host.test ip", 1, false, out, sizeof out));
    drop(&server_udp);
    drop(&server_tcp);
    verdict("dns");
}

// ---- table limits (services §3.1: 64 TCP, 32 UDP, 32 a client) ----

// A clone open and read: the conversation is held until the file is closed.
static int32_t take(struct ns *ns, const char *path, struct ns_file **f)
{
    char text[16];
    uint32_t got = 0;
    *f = nullptr;
    int32_t e = ns_open(ns, path, f);
    if (!e)
        e = ns_read(*f, 0, text, sizeof text, NODE_IO_FLAGS_WAIT, &got);
    if (e && *f) {
        ns_close(*f);
        *f = nullptr;
    }
    return e;
}

static void count_conv(void *ctx, const char *name, enum node_kind kind)
{
    (void)kind;
    *(unsigned *)ctx += name[0] >= '0' && name[0] <= '9';
}

// The conversations with a directory: those some client holds.
static bool wait_convs(struct ns *ns, const char *dir, unsigned least, unsigned most)
{
    unsigned n = 0;
    for (unsigned tries = 0; tries < 600; tries++, nap(50)) {
        n = 0;
        if (!ns_list(ns, dir, count_conv, &n) && n >= least && n <= most)
            return true;
    }
    vx_print("netcheck: %s has %u conversations", dir, n);
    return false;
}

// Run as `arg fill`, twice over: a client holds all it may, until netcheck
// opens a UDP conversation.
static void fill(struct ns *ns)
{
    static struct ns_file *held[32];
    for (unsigned i = 0; i < 32; i++)
        EXPECT(!take(ns, "/net/tcp/clone", &held[i]));
    struct ns_file *more;
    EXPECT(take(ns, "/net/tcp/clone", &more) == NODE_ERROR_NO_SPACE);
    EXPECT(take(ns, "/net/udp/clone", &more) == NODE_ERROR_NO_SPACE); // of both together
    verdict("limit-client");
    EXPECT(wait_convs(ns, "/net/udp", 1, 32));
    for (unsigned i = 0; i < 32; i++) {
        if (held[i])
            ns_close(held[i]);
    }
}

static void limits(struct ns *ns)
{
    // The fillers hold 64, and this client none: the next is one too many.
    EXPECT(wait_convs(ns, "/net/tcp", 64, 64));
    struct ns_file *more;
    EXPECT(take(ns, "/net/tcp/clone", &more) == NODE_ERROR_NO_SPACE);
    // UDP: a listener, 23 talking to it and the 8 calls it keeps are 32, with
    // 24 of them this client's.
    static struct conv l, c[23];
    EXPECT(made(ns, "/net/udp/clone", &l));
    EXPECT(l.ctl && command(&l, "announce *!9") == 0);
    for (unsigned i = 0; i < 23; i++) {
        uint32_t n = 0;
        EXPECT(made(ns, "/net/udp/clone", &c[i]));
        EXPECT(c[i].ctl && command(&c[i], "connect 127.0.0.1!9") == 0);
        EXPECT(c[i].data && !ns_write(c[i].data, 0, "x", 1, 0, &n));
        nap(5);
    }
    nap(200);
    EXPECT(take(ns, "/net/udp/clone", &more) == NODE_ERROR_NO_SPACE);
    for (unsigned i = 0; i < 23; i++)
        drop(&c[i]);
    drop(&l);
    EXPECT(wait_convs(ns, "/net/tcp", 0, 0));
    verdict("limits");
}

int vx_main(void)
{
    struct ns *ns = ns_from_startup();
    if (!ns)
        return 2;
    for (unsigned i = 0; vx_arg(i); i++) {
        if (!strcmp(vx_arg(i), "fill")) {
            fill(ns);
            for (;;)
                nap(60000); // a service that ends would be started again
        }
    }
    EXPECT(wait_text(ns, "/net/ipifc/0/status", "dhcp=bound addr=10.0.2.15 prefix=24"));
    verdict("dhcp");
    if (!failures) {
        limits(ns);
        echo(ns);
        refused(ns);
        hangup(ns);
        isolation(ns);
        listen(ns);
        EXPECT(ports(ns));
        six(ns);
        datagrams(ns);
        loopback(ns);
        names(ns);
        card(ns);
        restart(ns);
    }
    return failures ? 1 : 0;
}
