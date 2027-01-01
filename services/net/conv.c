// SPDX-License-Identifier: BSD-2-Clause
// TCP and UDP conversations and their files (services §3.1).
//
//   tcp/clone    a read gives "N\n": a new conversation, owned by that open
//                and gone when it is closed or its session ends
//   tcp/N/ctl    one command a write: connect A!P (held until it is answered),
//                announce [A!|*!]P, hangup (abort), close (send FIN),
//                keepalive [ms] (connected; 30000 with no number, 0 turns it off)
//   tcp/N/data   a read waits for bytes, 0 at the peer's FIN; a write waits for
//                room and may take less than it is given
//   tcp/N/listen a read waits for a call and gives "M\n": a new conversation,
//                owned by this open of listen
//   tcp/N/{local,remote,status,err}
//
// udp/ is the same, but: connect sets the peer and is answered at once; data is
// one datagram a read or write, cut to the reader's buffer; a call at listen is
// a datagram from a peer no conversation has; there is no close.
//
// An address A is IPv4 or IPv6, as inet_addr_parse reads it.
//
// A conversation is its session's: nothing of it opens for another, and its
// number gives nobody anything. Held reads and writes need the wait flag.
//
// A conversation whose owner lets go while connected is closed and kept, as an
// orphan with no directory, until the peer has its data or LINGER passes.
#include "net.h"

enum {
    TCP_CONVS = 64, // TCP conversations, with those waiting to be accepted
    UDP_CONVS = 32,
    CONVS = TCP_CONVS + UDP_CONVS,
    DATAGRAMS = 8,   // what a UDP conversation keeps unread; more are dropped
    PER_GRANT = 32,  // conversations of both, one client's
    BACKLOG = 8,     // calls a listener keeps
    RECEIVE = 16384, // what the card's receive slots take in one burst
    SEND = 64 * 1024,
};
#define LINGER_NS (30 * SECOND)
// The shortest and longest keep-alive interval taken, in milliseconds.
#define KEEPALIVE_MIN_MS 100u
#define KEEPALIVE_MAX_MS 3600000u
#define EPHEMERAL 49152u

enum kind : uint8_t {
    FREE,
    IDLE,
    DIALED, // connect was written
    LISTENING,
    PENDING,  // a call nobody has taken
    ACCEPTED, // a call that was taken
    ENDED,    // hung up, or dropped: why is in err
    ORPHAN,
};

struct datagram {
    uint16_t length;
    uint8_t bytes[INET_UDP_MAX];
};

static struct conv {
    enum kind kind;
    bool udp;
    uint32_t generation;
    struct tcp_conn conn;
    uint8_t *buffers; // SEND then RECEIVE
    struct nodetree_session *owner;
    uint64_t grant;
    struct conv *parent; // of a PENDING one
    uint64_t order;      // its place in the backlog
    struct treenode *dir;
    struct nodetree_source source; // outlives every node: never cleared
    // UDP: the addresses and ports, and what came and has not been read.
    struct inet_addr local, remote;
    bool shared; // local is a group's or a broadcast: never ours to lose
    uint16_t local_port, remote_port;
    struct datagram *queue; // DATAGRAMS of them, from first
    unsigned first, queued;
    bool refused; // an ICMP error to be told once
    // A held connect: its target, until its outcome has been told.
    struct inet_addr dialed;
    uint16_t dialed_port;
    bool connect_waits, dirty;
    uint64_t linger;
    const char *err;
} convs[CONVS];

static struct treenode *tcp_dir, *udp_dir;
static struct dispatch_timer flush_timer;
static uint64_t arrivals;

// ---- scope (services §3.1) ----

static const char *grant_word(const void *session, size_t *at)
{
    return nodeserve_word(&net.serve, session, at);
}

// The one place the grant words (inet/scope.h) are judged, for the caller whose
// request is running. No words, no scope; the endpoint's holder has no grant and
// needs none.
static bool permitted_to(uint64_t grant, enum inet_scope what, const char *proto,
                         const struct inet_addr *address, uint16_t port)
{
    return !grant ||
           inet_scope_permits(grant_word, nodetree_caller(net.tree), what, proto, address, port);
}

bool conv_permitted(enum inet_scope what)
{
    return permitted_to(nodetree_session_grant(nodetree_caller(net.tree)), what, "", nullptr, 0);
}

static unsigned number_of(const struct conv *c)
{
    unsigned i = (unsigned)(c - convs);
    return i < TCP_CONVS ? i : i - TCP_CONVS;
}

// ---- the table ----

static void flush(struct dispatch_timer *t);

// The stack calls this from inside itself, and a file's callback must not ready
// its own file: the waiters are woken from the loop.
static void wake(struct conv *c)
{
    c->dirty = true;
    dispatch_timer_arm(&net.loop, &flush_timer, 1, 0, flush);
}

static void unused(struct conv *c)
{
    if (c->kind == FREE)
        return;
    if (net.started && !c->udp)
        tcp_release(&net.tcp, &c->conn, net_now());
    if (c->dir) {
        struct treenode *dir = c->dir;
        c->dir = nullptr;
        nodetree_remove(dir);
    }
    vx_free(c->buffers);
    c->buffers = nullptr;
    vx_free(c->queue);
    c->queue = nullptr;
    c->owner = nullptr;
    c->parent = nullptr;
    c->kind = FREE;
    c->generation++;
}

// A free slot of the protocol's, made IDLE; an orphan gives way if there is none.
static struct conv *take(bool udp)
{
    struct conv *c = nullptr, *orphan = nullptr;
    for (unsigned i = udp ? TCP_CONVS : 0; i < (udp ? CONVS : TCP_CONVS) && !c; i++) {
        if (convs[i].kind == FREE)
            c = &convs[i];
        else if (convs[i].kind == ORPHAN && (!orphan || convs[i].linger < orphan->linger))
            orphan = &convs[i];
    }
    if (!c && orphan) {
        unused(orphan);
        c = orphan;
    }
    if (!c)
        return nullptr;
    tcp_conn_init(&c->conn, nullptr, 0, nullptr, 0);
    c->conn.owner = c;
    c->udp = udp;
    c->kind = IDLE;
    c->err = "";
    c->connect_waits = false;
    c->dialed = c->local = c->remote = (struct inet_addr){};
    c->dialed_port = c->local_port = c->remote_port = 0;
    c->first = c->queued = 0;
    c->shared = c->refused = false;
    return c;
}

static bool buffers(struct conv *c)
{
    if (c->udp) {
        c->queue = vx_alloc(DATAGRAMS * sizeof *c->queue);
        return c->queue != nullptr;
    }
    c->buffers = vx_alloc(SEND + RECEIVE);
    if (!c->buffers)
        return false;
    tcp_conn_init(&c->conn, c->buffers, SEND, c->buffers + SEND, RECEIVE);
    c->conn.owner = c;
    return true;
}

static unsigned held_by(uint64_t grant)
{
    unsigned n = 0;
    for (unsigned i = 0; i < CONVS; i++) {
        const struct conv *c = &convs[i];
        n += c->kind != FREE && c->kind != ORPHAN && c->kind != PENDING && c->grant == grant;
    }
    return n;
}

// Its owner lets go: what was sent still arrives, if the peer takes it.
static void release(struct conv *c)
{
    // The calls nobody took go with their listener.
    for (unsigned i = 0; i < CONVS; i++) {
        if (convs[i].kind == PENDING && convs[i].parent == c)
            unused(&convs[i]);
    }
    enum tcp_state s = c->conn.state;
    bool connected =
        (c->kind == DIALED || c->kind == ACCEPTED) && c->conn.syn_acked && s != TCP_CLOSED;
    // Data nobody will read is answered with a reset (RFC 9293 §3.6).
    if (c->udp || !connected || c->conn.rx_len) {
        unused(c);
        return;
    }
    struct treenode *dir = c->dir;
    c->dir = nullptr;
    c->owner = nullptr;
    c->kind = ORPHAN;
    c->linger = net_now() + LINGER_NS;
    nodetree_remove(dir);
    tcp_close(&net.tcp, &c->conn, net_now());
}

static void end(struct conv *c, const char *why)
{
    if (net.started && !c->udp)
        tcp_release(&net.tcp, &c->conn, net_now());
    c->kind = ENDED;
    c->err = why;
    wake(c);
}

// Whether a conversation's own address is one we have no longer.
static bool stranded(const struct conv *c)
{
    const struct inet_addr *local = c->udp ? &c->local : &c->conn.local;
    // A datagram to a group or to everyone made its call: that address was
    // never ours.
    return !inet_addr_any(local) && !(c->udp && c->shared) && !inet_is_ours(net_stack(), local);
}

void conv_drop(const char *why)
{
    for (unsigned i = 0; i < CONVS; i++) {
        struct conv *c = &convs[i];
        if (!stranded(c))
            continue;
        if (c->kind == DIALED || c->kind == ACCEPTED)
            end(c, why);
        else if (c->kind == PENDING || c->kind == ORPHAN)
            unused(c);
    }
}

static const char *error_text(enum tcp_error e)
{
    static const char *const text[] = {"", "refused", "reset", "timed out", "unreachable"};
    return text[e];
}

static const char *why_of(const struct conv *c)
{
    return *c->err ? c->err : error_text(c->conn.error);
}

// ---- what the stack says ----

// ---- UDP in ----

static bool udp_local(const struct conv *c, const struct inet_addr *to)
{
    return inet_addr_any(&c->local) || inet_addr_eq(&c->local, to);
}

static void enqueue(struct conv *c, const struct inet_udp *udp)
{
    if (c->queued == DATAGRAMS || udp->length > INET_UDP_MAX)
        return; // dropped, as a network may
    struct datagram *d = &c->queue[(c->first + c->queued++) % DATAGRAMS];
    d->length = (uint16_t)udp->length;
    memcpy(d->bytes, udp->data, udp->length);
    wake(c);
}

static unsigned waiting_at(const struct conv *l)
{
    unsigned waiting = 0;
    for (unsigned i = 0; i < CONVS; i++)
        waiting += convs[i].kind == PENDING && convs[i].parent == l;
    return waiting;
}

void conv_udp_input(const struct inet_addr *source, const struct inet_addr *destination,
                    const struct inet_udp *udp)
{
    struct conv *listener = nullptr;
    for (unsigned i = TCP_CONVS; i < CONVS; i++) {
        struct conv *c = &convs[i];
        if (c->kind == FREE || c->local_port != udp->destination_port)
            continue;
        if (c->kind == LISTENING) {
            if (udp_local(c, destination) && (!listener || !inet_addr_any(&c->local)))
                listener = c;
        } else if ((c->kind == DIALED || c->kind == ACCEPTED || c->kind == PENDING) &&
                   c->remote_port == udp->source_port && inet_addr_eq(&c->remote, source) &&
                   udp_local(c, destination)) {
            enqueue(c, udp);
            return;
        }
    }
    if (!listener || !udp->source_port || waiting_at(listener) >= BACKLOG)
        return;
    struct conv *c = take(true);
    if (!c || !buffers(c)) {
        if (c)
            c->kind = FREE;
        return;
    }
    c->kind = PENDING;
    c->parent = listener;
    c->grant = listener->grant;
    c->order = ++arrivals;
    c->local = *destination;
    // Judged now: after a change the old network's broadcast is not known.
    c->shared = inet_is_shared(net_stack(), destination);
    c->local_port = udp->destination_port;
    c->remote = *source;
    c->remote_port = udp->source_port;
    enqueue(c, udp);
    wake(c);
}

void conv_udp_failed(const struct inet_addr *destination, enum inet_unreachable why,
                     const uint8_t *head, size_t length)
{
    if (length < 4 || why == INET_UNREACHABLE_SIZE)
        return;
    uint16_t from = (uint16_t)(head[0] << 8 | head[1]), to = (uint16_t)(head[2] << 8 | head[3]);
    for (unsigned i = TCP_CONVS; i < CONVS; i++) {
        struct conv *c = &convs[i];
        if ((c->kind == DIALED || c->kind == ACCEPTED) && c->local_port == from &&
            c->remote_port == to && inet_addr_eq(&c->remote, destination)) {
            c->refused = true;
            c->err = why == INET_UNREACHABLE_PORT ? "refused" : "unreachable";
            wake(c);
        }
    }
}

// ---- what TCP says ----

struct tcp_conn *conv_accept(struct tcp_conn *listener)
{
    struct conv *l = listener->owner;
    unsigned waiting = 0;
    for (unsigned i = 0; i < CONVS; i++)
        waiting += convs[i].kind == PENDING && convs[i].parent == l;
    if (l->kind != LISTENING)
        return nullptr;
    // A full backlog gives up the oldest handshake not yet finished: SYNs that
    // are never answered cannot shut the listener.
    if (waiting >= BACKLOG) {
        struct tcp_conn *old = tcp_oldest_half_open(&net.tcp, listener);
        if (!old)
            return nullptr;
        unused(old->owner);
    }
    struct conv *c = take(false);
    if (!c || !buffers(c)) {
        if (c)
            c->kind = FREE;
        return nullptr;
    }
    c->kind = PENDING;
    c->parent = l;
    c->order = ++arrivals;
    return &c->conn;
}

void conv_event(struct tcp_conn *conn)
{
    wake(conn->owner);
}

static void flush(struct dispatch_timer *t)
{
    (void)t;
    for (unsigned i = 0; i < CONVS; i++) {
        struct conv *c = &convs[i];
        if (!c->dirty)
            continue;
        c->dirty = false;
        switch (c->kind) {
        case PENDING:
            if (c->udp)
                nodetree_ready(net.tree, &c->parent->source);
            else if (c->conn.state == TCP_CLOSED)
                unused(c); // it was reset before anyone took it
            else if (c->conn.syn_acked)
                nodetree_ready(net.tree, &c->parent->source);
            break;
        case ORPHAN:
            if (c->conn.state == TCP_CLOSED || c->conn.rx_len)
                unused(c);
            break;
        case FREE:
            break;
        default:
            nodetree_ready(net.tree, &c->source);
        }
    }
}

void conv_tick(uint64_t now)
{
    for (unsigned i = 0; i < CONVS; i++) {
        if (convs[i].kind == ORPHAN && now >= convs[i].linger)
            unused(&convs[i]);
    }
}

uint64_t conv_deadline(void)
{
    uint64_t next = INET_NEVER;
    for (unsigned i = 0; i < CONVS; i++) {
        if (convs[i].kind == ORPHAN && convs[i].linger < next)
            next = convs[i].linger;
    }
    return next;
}

// ---- commands ----

static bool number(const char **s, const char *end, uint32_t max, uint32_t *out)
{
    const char *p = *s;
    uint32_t v = 0;
    while (p < end && *p >= '0' && *p <= '9' && v <= max)
        v = v * 10 + (uint32_t)(*p++ - '0');
    if (p == *s || v > max)
        return false;
    *s = p;
    *out = v;
    return true;
}

// "addr!port", "*!port" or "port"; *address all zero for the last two.
static bool target(const char *s, const char *end, struct inet_addr *address, uint16_t *port)
{
    const char *bang = s;
    while (bang < end && *bang != '!')
        bang++;
    *address = (struct inet_addr){};
    if (bang < end) {
        if (!(bang - s == 1 && *s == '*') && !inet_addr_parse(s, (size_t)(bang - s), address))
            return false;
        s = bang + 1;
    }
    uint32_t p;
    if (!number(&s, end, 65535, &p) || !p || s != end)
        return false;
    *port = (uint16_t)p;
    return true;
}

// Whether any address at all: "::" and "0.0.0.0" are not.
static bool one_address(const struct inet_addr *a)
{
    const struct inet_addr zero4 = inet_v4(0);
    return !inet_addr_any(a) && !inet_addr_eq(a, &zero4);
}

static bool udp_port_used(uint16_t port)
{
    for (unsigned i = TCP_CONVS; i < CONVS; i++) {
        if (convs[i].kind != FREE && convs[i].kind != IDLE && convs[i].local_port == port)
            return true;
    }
    return false;
}

// A UDP conversation's peer is set at once: nothing is sent.
static enum node_error udp_connect(struct conv *c, const struct inet_addr *address, uint16_t port)
{
    struct inet_addr local;
    enum inet_error e = inet_source(net_stack(), address, &local);
    if (e) {
        c->err = e == INET_NO_ADDRESS ? "no address" : "unreachable";
        return NODE_ERROR_IO;
    }
    // A random source port (RFC 6056) that none of ours has.
    uint16_t from = 0;
    for (unsigned tries = 0; !from && tries < 16; tries++) {
        uint16_t p = (uint16_t)(EPHEMERAL + net_random() % 16384);
        if (!udp_port_used(p))
            from = p;
    }
    if (!from)
        return NODE_ERROR_NO_SPACE;
    if (!buffers(c))
        return NODE_ERROR_NO_SPACE;
    c->local = local;
    c->local_port = from;
    c->remote = *address;
    c->remote_port = port;
    c->kind = DIALED;
    return NODE_OK;
}

static enum node_error connect_to(struct conv *c, const char *s, const char *end_of)
{
    struct inet_addr address;
    uint16_t port;
    if (!target(s, end_of, &address, &port) || !one_address(&address) ||
        inet_addr_multicast(&address))
        return NODE_ERROR_INVALID;
    bool same = c->kind == DIALED && !c->udp && inet_addr_eq(&c->dialed, &address) &&
                c->dialed_port == port;
    // The held write, tried again, or one more for the same place.
    if (same && c->connect_waits) {
        if (c->conn.syn_acked) {
            c->connect_waits = false;
            return NODE_OK;
        }
        if (c->conn.state != TCP_CLOSED)
            return NODE_ERROR_WOULD_BLOCK;
        c->connect_waits = false;
        return NODE_ERROR_IO;
    }
    // A held connect that was hung up.
    if (c->kind == ENDED && c->connect_waits) {
        c->connect_waits = false;
        return NODE_ERROR_IO;
    }
    if (c->kind != IDLE)
        return NODE_ERROR_EXISTS;
    if (!permitted_to(c->grant, INET_SCOPE_DIAL, c->udp ? "udp" : "tcp", &address, port))
        return NODE_ERROR_DENIED;
    if (!net.started) {
        c->err = "no interface";
        return NODE_ERROR_IO;
    }
    if (c->udp)
        return udp_connect(c, &address, port);
    struct inet_addr local;
    enum inet_error e = inet_source(net_stack(), &address, &local);
    if (e) {
        c->err = e == INET_NO_ADDRESS ? "no address" : "unreachable";
        return NODE_ERROR_IO;
    }
    if (!buffers(c))
        return NODE_ERROR_NO_SPACE;
    // A random source port (RFC 6056).
    bool started = false;
    for (unsigned tries = 0; !started && tries < 16; tries++)
        started = tcp_connect(&net.tcp, &c->conn, (uint16_t)(EPHEMERAL + net_random() % 16384),
                              &address, port, net_now());
    if (!started) {
        vx_free(c->buffers);
        c->buffers = nullptr;
        return NODE_ERROR_EXISTS;
    }
    c->kind = DIALED;
    c->dialed = address;
    c->dialed_port = port;
    c->connect_waits = true;
    return NODE_ERROR_WOULD_BLOCK;
}

static enum node_error announce(struct conv *c, const char *s, const char *end_of)
{
    struct inet_addr address;
    uint16_t port;
    if (!target(s, end_of, &address, &port))
        return NODE_ERROR_INVALID;
    if (c->kind != IDLE)
        return NODE_ERROR_EXISTS;
    if (!permitted_to(c->grant, INET_SCOPE_LISTEN, c->udp ? "udp" : "tcp", &address, port))
        return NODE_ERROR_DENIED;
    if (!net.started) {
        c->err = "no interface";
        return NODE_ERROR_IO;
    }
    if (!one_address(&address)) {
        address = (struct inet_addr){};
    } else if (!inet_is_ours(net_stack(), &address)) {
        c->err = "not our address";
        return NODE_ERROR_INVALID;
    }
    if (c->udp) {
        // The DHCP client's.
        bool taken = port == DHCP_CLIENT_PORT;
        for (unsigned i = TCP_CONVS; i < CONVS && !taken; i++) {
            const struct conv *k = &convs[i];
            taken = k->kind == LISTENING && k->local_port == port &&
                    (inet_addr_any(&address) || inet_addr_any(&k->local) ||
                     inet_addr_eq(&k->local, &address));
        }
        if (taken) {
            c->err = "address in use";
            return NODE_ERROR_EXISTS;
        }
        c->local = address;
        c->local_port = port;
    } else if (!tcp_listen(&net.tcp, &c->conn, &address, port)) {
        c->err = "address in use";
        return NODE_ERROR_EXISTS;
    }
    c->kind = LISTENING;
    return NODE_OK;
}

// text: the milliseconds, or null for the usual interval.
static enum node_error keepalive(struct conv *c, const char *text, const char *end_of)
{
    uint32_t ms = (uint32_t)(TCP_KEEPALIVE_NS / 1000000);
    if (text && (!number(&text, end_of, KEEPALIVE_MAX_MS, &ms) || text != end_of ||
                 (ms && ms < KEEPALIVE_MIN_MS)))
        return NODE_ERROR_INVALID;
    if ((c->kind != DIALED && c->kind != ACCEPTED) || !c->conn.syn_acked ||
        c->conn.state == TCP_CLOSED) {
        c->err = "not connected";
        return NODE_ERROR_INVALID;
    }
    tcp_keepalive(&net.tcp, &c->conn, (uint64_t)ms * 1000000, net_now());
    return NODE_OK;
}

static enum node_error command(struct conv *c, const char *s, size_t n)
{
    const char *end_of = s + n;
    if (n > 8 && !memcmp(s, "connect ", 8))
        return connect_to(c, s + 8, end_of);
    if (n > 9 && !memcmp(s, "announce ", 9))
        return announce(c, s + 9, end_of);
    if (n == 6 && !memcmp(s, "hangup", 6)) {
        for (unsigned i = 0; i < CONVS; i++) {
            if (convs[i].kind == PENDING && convs[i].parent == c)
                unused(&convs[i]);
        }
        if (c->kind != IDLE && c->kind != ENDED)
            end(c, "hung up");
        return NODE_OK;
    }
    if (n == 5 && !memcmp(s, "close", 5) && !c->udp) {
        if ((c->kind != DIALED && c->kind != ACCEPTED) || !c->conn.syn_acked ||
            c->conn.state == TCP_CLOSED) {
            c->err = "not connected";
            return NODE_ERROR_INVALID;
        }
        tcp_close(&net.tcp, &c->conn, net_now());
        wake(c);
        return NODE_OK;
    }
    if (n >= 9 && !memcmp(s, "keepalive", 9) && (n == 9 || s[9] == ' ') && !c->udp)
        return keepalive(c, n == 9 ? nullptr : s + 10, end_of);
    // ttl and tos are not built: refused, never ignored.
    return NODE_ERROR_UNSUPPORTED;
}

// ---- the files of one conversation ----

static bool owns(const struct conv *c)
{
    return nodetree_caller(net.tree) == c->owner;
}

// The state of a fid is the generation it was opened on.
static enum node_error open_owned(void *ctx, void **open)
{
    struct conv *c = ctx;
    if (!owns(c))
        return NODE_ERROR_DENIED;
    *open = (void *)(uintptr_t)(c->generation + 1);
    return NODE_OK;
}

static enum node_error open_seen(void *ctx, void **open)
{
    struct conv *c = ctx;
    if (!owns(c) && !conv_permitted(INET_SCOPE_INSPECT))
        return NODE_ERROR_DENIED;
    *open = (void *)(uintptr_t)(c->generation + 1);
    return NODE_OK;
}

static void close_none(void *ctx, void *open)
{
    (void)ctx;
    (void)open;
}

static bool current(const struct conv *c, const void *open)
{
    return (uintptr_t)open == c->generation + 1u;
}

static enum node_error ctl_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                 uint32_t size, uint32_t *count)
{
    (void)offset;
    struct conv *c = ctx;
    if (!current(c, open))
        return NODE_ERROR_NOT_FOUND;
    uint32_t n = size && data[size - 1] == '\n' ? size - 1 : size;
    enum node_error e = command(c, (const char *)data, n);
    *count = size;
    return e;
}

static enum node_error data_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                 uint32_t max, uint32_t *count)
{
    (void)offset; // a stream
    struct conv *c = ctx;
    *count = 0;
    if (!current(c, open))
        return NODE_ERROR_NOT_FOUND;
    if (c->kind == ENDED)
        return NODE_ERROR_IO;
    if (c->kind != DIALED && c->kind != ACCEPTED)
        return NODE_ERROR_INVALID;
    if (c->udp) {
        if (c->refused) {
            c->refused = false;
            return NODE_ERROR_IO;
        }
        if (!c->queued)
            return NODE_ERROR_WOULD_BLOCK;
        const struct datagram *d = &c->queue[c->first];
        *count = d->length < max ? d->length : max;
        memcpy(buffer, d->bytes, *count);
        c->first = (c->first + 1) % DATAGRAMS;
        c->queued--;
        return NODE_OK;
    }
    if (!c->conn.syn_acked)
        return c->conn.state == TCP_CLOSED ? NODE_ERROR_IO : NODE_ERROR_WOULD_BLOCK;
    *count = (uint32_t)tcp_read(&net.tcp, &c->conn, buffer, max, net_now());
    if (*count || !max || tcp_at_end(&c->conn))
        return NODE_OK;
    if (c->conn.state == TCP_CLOSED)
        return c->conn.error ? NODE_ERROR_IO : NODE_OK;
    return NODE_ERROR_WOULD_BLOCK;
}

static enum node_error data_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                  uint32_t size, uint32_t *count)
{
    (void)offset;
    struct conv *c = ctx;
    *count = 0;
    if (!current(c, open))
        return NODE_ERROR_NOT_FOUND;
    if (c->kind == ENDED)
        return NODE_ERROR_IO;
    if (c->kind != DIALED && c->kind != ACCEPTED)
        return NODE_ERROR_INVALID;
    if (c->udp) {
        if (c->refused) {
            c->refused = false;
            return NODE_ERROR_IO;
        }
        enum inet_error e = inet_udp_send(net_stack(), c->local_port, &c->local, &c->remote,
                                          c->remote_port, data, size, net_now());
        if (e == INET_TOO_BIG) {
            c->err = "too long";
            return NODE_ERROR_INVALID;
        }
        if (e) {
            c->err = "unreachable";
            return NODE_ERROR_IO;
        }
        *count = size;
        return NODE_OK;
    }
    if (c->conn.state == TCP_CLOSED || c->conn.closing)
        return NODE_ERROR_IO;
    if (!c->conn.syn_acked)
        return NODE_ERROR_WOULD_BLOCK;
    *count = (uint32_t)tcp_write(&net.tcp, &c->conn, data, size, net_now());
    return *count || !size ? NODE_OK : NODE_ERROR_WOULD_BLOCK;
}

static void give_text(const char *text, size_t n, uint64_t offset, uint8_t *buffer, uint32_t max,
                      uint32_t *count)
{
    *count = offset >= n ? 0 : (uint32_t)(n - offset < max ? n - offset : max);
    if (*count)
        memcpy(buffer, text + offset, *count);
}

static size_t endpoint_text(char *out, size_t size, const struct inet_addr *a, uint16_t port)
{
    char text[INET_ADDR_TEXT] = "*";
    if (!inet_addr_any(a))
        inet_addr_format(text, a);
    return vx_snprintf(out, size, "%s!%u\n", text, port);
}

static size_t local_text(const struct conv *c, char *out, size_t size)
{
    return c->udp ? endpoint_text(out, size, &c->local, c->local_port)
                  : endpoint_text(out, size, &c->conn.local, c->conn.local_port);
}

static size_t remote_text(const struct conv *c, char *out, size_t size)
{
    return c->udp ? endpoint_text(out, size, &c->remote, c->remote_port)
                  : endpoint_text(out, size, &c->conn.remote, c->conn.remote_port);
}

static const char *state_name(const struct conv *c)
{
    static const char *const tcp[] = {"Closed",      "Listen",   "Syn_sent", "Syn_received",
                                      "Established", "Finwait1", "Finwait2", "Close_wait",
                                      "Closing",     "Last_ack"};
    if (c->kind == IDLE)
        return "Idle";
    if (c->kind == ENDED)
        return "Closed";
    if (c->udp)
        return c->kind == LISTENING ? "Announced" : "Connected";
    return tcp[c->conn.state];
}

static size_t status_text(const struct conv *c, char *out, size_t size)
{
    if (c->udp)
        return vx_snprintf(out, size, "udp/%u %s queued=%u\n", number_of(c), state_name(c),
                           c->queued);
    return vx_snprintf(out, size, "tcp/%u %s rx=%llu tx=%llu\n", number_of(c), state_name(c),
                       (unsigned long long)c->conn.rx_len, (unsigned long long)c->conn.tx_len);
}

#define TEXT_READ(name, ...)                                                                       \
    static enum node_error name(void *ctx, void *open, uint64_t offset, uint8_t *buffer,           \
                                uint32_t max, uint32_t *count)                                     \
    {                                                                                              \
        struct conv *c = ctx;                                                                      \
        *count = 0;                                                                                \
        if (!current(c, open))                                                                     \
            return NODE_ERROR_NOT_FOUND;                                                           \
        char text[128];                                                                            \
        size_t n = __VA_ARGS__;                                                                    \
        give_text(text, n < sizeof text ? n : sizeof text - 1, offset, buffer, max, count);        \
        return NODE_OK;                                                                            \
    }

TEXT_READ(local_read, local_text(c, text, sizeof text))
TEXT_READ(remote_read, remote_text(c, text, sizeof text))
TEXT_READ(status_read, status_text(c, text, sizeof text))
TEXT_READ(err_read, vx_snprintf(text, sizeof text, "%s\n", why_of(c)))

static const struct nodetree_file_ops ctl_ops = {
    .open = open_owned, .close = close_none, .write = ctl_write};
static const struct nodetree_file_ops data_ops = {
    .open = open_owned, .close = close_none, .read = data_read, .write = data_write};
static const struct nodetree_file_ops local_ops = {
    .open = open_seen, .close = close_none, .read = local_read, .pure = true};
static const struct nodetree_file_ops remote_ops = {
    .open = open_seen, .close = close_none, .read = remote_read, .pure = true};
static const struct nodetree_file_ops status_ops = {
    .open = open_seen, .close = close_none, .read = status_read, .pure = true};
static const struct nodetree_file_ops err_ops = {
    .open = open_owned, .close = close_none, .read = err_read, .pure = true};

// ---- clone and listen: an open that owns what it made ----

struct made {
    struct conv *conv; // null: nothing yet
    uint32_t generation;
};

static enum node_error made_open(void *ctx, void **open)
{
    (void)ctx;
    *open = vx_alloc(sizeof(struct made));
    return *open ? NODE_OK : NODE_ERROR_NO_SPACE;
}

// listen opens only for its conversation's owner.
static enum node_error listen_open(void *ctx, void **open)
{
    return owns(ctx) ? made_open(ctx, open) : NODE_ERROR_DENIED;
}

static void made_close(void *ctx, void *open)
{
    (void)ctx;
    struct made *m = open;
    if (m->conv && m->conv->generation == m->generation && m->conv->kind != FREE)
        release(m->conv);
    vx_free(m);
}

static void made_read(const struct made *m, uint64_t offset, uint8_t *buffer, uint32_t max,
                      uint32_t *count)
{
    char text[8];
    size_t n = vx_snprintf(text, sizeof text, "%u\n", number_of(m->conv));
    give_text(text, n, offset, buffer, max, count);
}

static const struct nodetree_file_ops listen_file;

// The files of a conversation that has an owner. False: no memory.
static bool publish(struct conv *c, struct made *m)
{
    static const struct {
        const char *name;
        const struct nodetree_file_ops *ops;
        uint32_t rights;
    } files[] = {
        {"ctl", &ctl_ops, NODE_RIGHTS_WRITE},
        {"data", &data_ops, NODE_RIGHTS_READ | NODE_RIGHTS_WRITE},
        {"local", &local_ops, NODE_RIGHTS_READ},
        {"remote", &remote_ops, NODE_RIGHTS_READ},
        {"status", &status_ops, NODE_RIGHTS_READ},
        {"err", &err_ops, NODE_RIGHTS_READ},
    };
    char name[8];
    size_t n = vx_snprintf(name, sizeof name, "%u", number_of(c));
    name[n] = '\0';
    c->dir = nodetree_add_dir(c->udp ? udp_dir : tcp_dir, name);
    if (!c->dir)
        return false;
    for (unsigned i = 0; i < sizeof files / sizeof *files; i++) {
        struct treenode *file = nodetree_add_file(c->dir, files[i].name, files[i].ops, c);
        if (!file)
            return false;
        nodetree_set_rights(file, files[i].rights);
        nodetree_set_source(file, &c->source);
    }
    struct treenode *file = nodetree_add_file(c->dir, "listen", &listen_file, c);
    if (!file)
        return false;
    nodetree_set_rights(file, NODE_RIGHTS_READ);
    nodetree_set_source(file, &c->source);
    m->conv = c;
    m->generation = c->generation;
    return true;
}

static enum node_error listen_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                   uint32_t max, uint32_t *count)
{
    struct conv *l = ctx;
    struct made *m = open;
    *count = 0;
    if (m->conv) { // the call this open took
        if (m->conv->generation == m->generation)
            made_read(m, offset, buffer, max, count);
        return NODE_OK;
    }
    if (l->kind == ENDED)
        return NODE_ERROR_IO;
    if (l->kind != LISTENING)
        return NODE_ERROR_INVALID;
    struct conv *c = nullptr;
    for (unsigned i = 0; i < CONVS; i++) {
        struct conv *k = &convs[i];
        if (k->kind == PENDING && k->parent == l &&
            (k->udp || (k->conn.syn_acked && k->conn.state != TCP_CLOSED)) &&
            (!c || k->order < c->order))
            c = k;
    }
    if (!c)
        return NODE_ERROR_WOULD_BLOCK;
    if (held_by(l->grant) >= PER_GRANT)
        return NODE_ERROR_NO_SPACE;
    c->owner = l->owner;
    c->grant = l->grant;
    c->parent = nullptr;
    c->kind = ACCEPTED;
    c->err = "";
    if (!publish(c, m)) {
        unused(c);
        return NODE_ERROR_NO_SPACE;
    }
    made_read(m, offset, buffer, max, count);
    return NODE_OK;
}

static const struct nodetree_file_ops listen_file = {
    .open = listen_open, .close = made_close, .read = listen_read};

static enum node_error clone_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                  uint32_t max, uint32_t *count)
{
    struct made *m = open;
    bool udp = ctx != nullptr;
    *count = 0;
    if (!m->conv) {
        struct nodetree_session *s = nodetree_caller(net.tree);
        uint64_t grant = nodetree_session_grant(s);
        if (held_by(grant) >= PER_GRANT)
            return NODE_ERROR_NO_SPACE;
        struct conv *c = take(udp);
        if (!c)
            return NODE_ERROR_NO_SPACE;
        c->owner = s;
        c->grant = grant;
        if (!publish(c, m)) {
            unused(c);
            return NODE_ERROR_NO_SPACE;
        }
    }
    if (m->conv->generation == m->generation)
        made_read(m, offset, buffer, max, count);
    return NODE_OK;
}

static const struct nodetree_file_ops clone_ops = {
    .open = made_open, .close = made_close, .read = clone_read};

// One protocol's directory with its clone. udp: any pointer but null.
static struct treenode *protocol(struct treenode *root, const char *name, bool udp)
{
    struct treenode *dir = nodetree_add_dir(root, name);
    struct treenode *clone =
        dir ? nodetree_add_file(dir, "clone", &clone_ops, udp ? convs : nullptr) : nullptr;
    if (!clone)
        return nullptr;
    nodetree_set_rights(clone, NODE_RIGHTS_READ);
    return dir;
}

bool conv_setup(struct treenode *root)
{
    tcp_dir = protocol(root, "tcp", false);
    udp_dir = protocol(root, "udp", true);
    return tcp_dir && udp_dir;
}
