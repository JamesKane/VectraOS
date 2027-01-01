// SPDX-License-Identifier: BSD-2-Clause
// TCP conversations and their files (services §3.1).
//
//   tcp/clone    a read gives "N\n": a new conversation, owned by that open
//                and gone when it is closed or its session ends
//   tcp/N/ctl    one command a write: connect A!P (held until it is answered),
//                announce [A!|*!]P, hangup (abort), close (send FIN)
//   tcp/N/data   a read waits for bytes, 0 at the peer's FIN; a write waits for
//                room and may take less than it is given
//   tcp/N/listen a read waits for a call and gives "M\n": a new conversation,
//                owned by this open of listen
//   tcp/N/{local,remote,status,err}
//
// A conversation is its session's: nothing of it opens for another, and its
// number gives nobody anything. Held reads and writes need the wait flag.
//
// A conversation whose owner lets go while connected is closed and kept, as an
// orphan with no directory, until the peer has its data or LINGER passes.
#include "net.h"

enum {
    CONVS = 64,      // TCP conversations, with those waiting to be accepted
    PER_GRANT = 32,  // of them, one client's
    BACKLOG = 8,     // calls a listener keeps
    RECEIVE = 16384, // what the card's receive slots take in one burst
    SEND = 64 * 1024,
};
#define LINGER_NS (30 * SECOND)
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

static struct conv {
    enum kind kind;
    uint32_t generation;
    struct tcp_conn conn;
    uint8_t *buffers; // SEND then RECEIVE
    struct nodetree_session *owner;
    uint64_t grant;
    struct conv *parent; // of a PENDING one
    uint64_t order;      // its place in the backlog
    struct treenode *dir;
    struct nodetree_source source; // outlives every node: never cleared
    // A held connect: its target, until its outcome has been told.
    uint32_t dialed;
    uint16_t dialed_port;
    bool connect_waits, dirty;
    uint64_t linger;
    const char *err;
} convs[CONVS];

static struct treenode *tcp_dir;
static struct dispatch_timer flush_timer;
static uint64_t arrivals;

// ---- scope (services §3.1) ----

enum scope { SCOPE_DIAL, SCOPE_LISTEN, SCOPE_INSPECT };

// '*' alone, or at the end of a part, stands for the rest of that part.
static bool matches(const char *pattern, const char *end, const char *s)
{
    while (pattern < end && *pattern != '*' && *pattern == *s)
        pattern++, s++;
    return pattern < end && *pattern == '*' ? pattern + 1 == end : pattern == end && !*s;
}

// proto!host!port, each part by itself.
static bool dial_matches(const char *pattern, uint32_t address, uint16_t port)
{
    char host[16], number[8];
    size_t h = vx_snprintf(host, sizeof host, "%u.%u.%u.%u", address >> 24, address >> 16 & 255,
                           address >> 8 & 255, address & 255);
    size_t n = vx_snprintf(number, sizeof number, "%u", port);
    host[h] = number[n] = '\0';
    const char *part[3] = {"tcp", host, number};
    for (unsigned i = 0; i < 3; i++) {
        const char *end = pattern;
        while (*end && *end != '!')
            end++;
        if (!matches(pattern, end, part[i]) || (i < 2 ? !*end : *end))
            return false;
        pattern = end + 1;
    }
    return true;
}

// The one place the grant words `dial [proto!host!port]`, `listen [port]` and
// `inspect` are judged, for the caller whose request is running. No words, no
// scope; the endpoint's holder has no grant and needs none.
static bool permitted(uint64_t grant, enum scope what, uint32_t address, uint16_t port)
{
    static const char *const names[] = {"dial", "listen", "inspect"};
    if (!grant)
        return true;
    const struct nodetree_session *session = nodetree_caller(net.tree);
    size_t at = 0;
    const char *word = nodeserve_word(&net.serve, session, &at);
    while (word) {
        bool ours = !strcmp(word, names[what]);
        word = nodeserve_word(&net.serve, session, &at);
        if (!ours)
            continue;
        // A pattern follows, or nothing that narrows it.
        bool another =
            !word || !strcmp(word, "dial") || !strcmp(word, "listen") || !strcmp(word, "inspect");
        if (another || what == SCOPE_INSPECT)
            return true;
        if (what == SCOPE_DIAL && dial_matches(word, address, port))
            return true;
        if (what == SCOPE_LISTEN) {
            char number[8];
            size_t n = vx_snprintf(number, sizeof number, "%u", port);
            number[n] = '\0';
            if (matches(word, word + strlen(word), number))
                return true;
        }
    }
    return false;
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
    if (net.started)
        tcp_release(&net.tcp, &c->conn, net_now());
    if (c->dir) {
        struct treenode *dir = c->dir;
        c->dir = nullptr;
        nodetree_remove(dir);
    }
    vx_free(c->buffers);
    c->buffers = nullptr;
    c->owner = nullptr;
    c->parent = nullptr;
    c->kind = FREE;
    c->generation++;
}

// A free slot, made IDLE; an orphan gives way if there is none.
static struct conv *take(void)
{
    struct conv *c = nullptr, *orphan = nullptr;
    for (unsigned i = 0; i < CONVS && !c; i++) {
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
    c->kind = IDLE;
    c->err = "";
    c->connect_waits = false;
    c->dialed = 0;
    c->dialed_port = 0;
    return c;
}

static bool buffers(struct conv *c)
{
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
    if (!connected || c->conn.rx_len) {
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
    if (net.started)
        tcp_release(&net.tcp, &c->conn, net_now());
    c->kind = ENDED;
    c->err = why;
    wake(c);
}

void conv_drop_all(const char *why)
{
    for (unsigned i = 0; i < CONVS; i++) {
        struct conv *c = &convs[i];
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

struct tcp_conn *conv_accept(struct tcp_conn *listener)
{
    struct conv *l = listener->owner;
    unsigned waiting = 0;
    for (unsigned i = 0; i < CONVS; i++)
        waiting += convs[i].kind == PENDING && convs[i].parent == l;
    if (l->kind != LISTENING || waiting >= BACKLOG)
        return nullptr;
    struct conv *c = take();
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
            if (c->conn.state == TCP_CLOSED)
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

// "a.b.c.d!port", "*!port" or "port"; *address 0 for the last two.
static bool target(const char *s, const char *end, uint32_t *address, uint16_t *port)
{
    const char *bang = s;
    while (bang < end && *bang != '!')
        bang++;
    *address = 0;
    if (bang < end) {
        if (bang - s == 1 && *s == '*') {
            s = bang;
        } else {
            for (unsigned i = 0; i < 4; i++) {
                uint32_t part;
                if (!number(&s, bang, 255, &part) || (i < 3 && (s == bang || *s++ != '.')))
                    return false;
                *address = *address << 8 | part;
            }
        }
        if (s != bang)
            return false;
        s++;
    }
    uint32_t p;
    if (!number(&s, end, 65535, &p) || !p || s != end)
        return false;
    *port = (uint16_t)p;
    return true;
}

static enum node_error connect_to(struct conv *c, const char *s, const char *end_of)
{
    uint32_t address;
    uint16_t port;
    if (!target(s, end_of, &address, &port) || !address)
        return NODE_ERROR_INVALID;
    bool same = c->kind == DIALED && c->dialed == address && c->dialed_port == port;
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
    if (!permitted(c->grant, SCOPE_DIAL, address, port))
        return NODE_ERROR_DENIED;
    if (!net.started || !net.inet.address) {
        c->err = "no address";
        return NODE_ERROR_IO;
    }
    if ((address & net.inet.mask) != (net.inet.address & net.inet.mask) && !net.inet.gateway) {
        c->err = "unreachable";
        return NODE_ERROR_IO;
    }
    if (!buffers(c))
        return NODE_ERROR_NO_SPACE;
    // A random source port (RFC 6056).
    bool started = false;
    for (unsigned tries = 0; !started && tries < 16; tries++)
        started = tcp_connect(&net.tcp, &c->conn, (uint16_t)(EPHEMERAL + net_random() % 16384),
                              address, port, net_now());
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
    uint32_t address;
    uint16_t port;
    if (!target(s, end_of, &address, &port))
        return NODE_ERROR_INVALID;
    if (c->kind != IDLE)
        return NODE_ERROR_EXISTS;
    if (!permitted(c->grant, SCOPE_LISTEN, address, port))
        return NODE_ERROR_DENIED;
    // One interface: its address is the only one there is to honour.
    if (address && (!net.started || address != net.inet.address)) {
        c->err = "not our address";
        return NODE_ERROR_INVALID;
    }
    if (!net.started) {
        c->err = "no interface";
        return NODE_ERROR_IO;
    }
    if (!tcp_listen(&net.tcp, &c->conn, port)) {
        c->err = "address in use";
        return NODE_ERROR_EXISTS;
    }
    c->kind = LISTENING;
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
    if (n == 5 && !memcmp(s, "close", 5)) {
        if ((c->kind != DIALED && c->kind != ACCEPTED) || !c->conn.syn_acked ||
            c->conn.state == TCP_CLOSED) {
            c->err = "not connected";
            return NODE_ERROR_INVALID;
        }
        tcp_close(&net.tcp, &c->conn, net_now());
        wake(c);
        return NODE_OK;
    }
    // keepalive, ttl and tos are not built: refused, never ignored.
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
    if (!owns(c) &&
        !permitted(nodetree_session_grant(nodetree_caller(net.tree)), SCOPE_INSPECT, 0, 0))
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

static size_t endpoint_text(char *out, size_t size, uint32_t a, uint16_t port)
{
    return vx_snprintf(out, size, "%u.%u.%u.%u!%u\n", a >> 24, a >> 16 & 255, a >> 8 & 255, a & 255,
                       port);
}

static const char *state_name(const struct conv *c)
{
    static const char *const tcp[] = {"Closed",      "Listen",   "Syn_sent", "Syn_received",
                                      "Established", "Finwait1", "Finwait2", "Close_wait",
                                      "Closing",     "Last_ack"};
    return c->kind == IDLE ? "Idle" : c->kind == ENDED ? "Closed" : tcp[c->conn.state];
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

TEXT_READ(local_read, endpoint_text(text, sizeof text, c->kind == IDLE ? 0 : net.inet.address,
                                    c->conn.local_port))
TEXT_READ(remote_read, endpoint_text(text, sizeof text, c->conn.remote, c->conn.remote_port))
TEXT_READ(status_read,
          vx_snprintf(text, sizeof text, "tcp/%u %s rx=%llu tx=%llu\n", (unsigned)(c - convs),
                      state_name(c), (unsigned long long)c->conn.rx_len,
                      (unsigned long long)c->conn.tx_len))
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
    // listen opens only for its conversation's owner; clone for anyone.
    if (ctx && !owns(ctx))
        return NODE_ERROR_DENIED;
    *open = vx_alloc(sizeof(struct made));
    return *open ? NODE_OK : NODE_ERROR_NO_SPACE;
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
    size_t n = vx_snprintf(text, sizeof text, "%u\n", (unsigned)(m->conv - convs));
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
    size_t n = vx_snprintf(name, sizeof name, "%u", (unsigned)(c - convs));
    name[n] = '\0';
    c->dir = nodetree_add_dir(tcp_dir, name);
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
        if (k->kind == PENDING && k->parent == l && k->conn.syn_acked &&
            k->conn.state != TCP_CLOSED && (!c || k->order < c->order))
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
    .open = made_open, .close = made_close, .read = listen_read};

static enum node_error clone_read(void *ctx, void *open, uint64_t offset, uint8_t *buffer,
                                  uint32_t max, uint32_t *count)
{
    (void)ctx;
    struct made *m = open;
    *count = 0;
    if (!m->conv) {
        struct nodetree_session *s = nodetree_caller(net.tree);
        uint64_t grant = nodetree_session_grant(s);
        if (held_by(grant) >= PER_GRANT)
            return NODE_ERROR_NO_SPACE;
        struct conv *c = take();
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

bool conv_setup(struct treenode *root)
{
    tcp_dir = nodetree_add_dir(root, "tcp");
    struct treenode *clone =
        tcp_dir ? nodetree_add_file(tcp_dir, "clone", &clone_ops, nullptr) : nullptr;
    if (!clone)
        return false;
    nodetree_set_rights(clone, NODE_RIGHTS_READ);
    return true;
}
