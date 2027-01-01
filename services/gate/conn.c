// SPDX-License-Identifier: BSD-2-Clause
// gate's listener and connections (M05-1 §4.1). A connection is a conversation
// of net's, taken from /net/tcp/N/listen, with the state machine of
// lib/gateconn over it. factotum answers its handshake; the key it then names
// is looked up before any byte goes back.
#include "export.h"
#include "transfer.h"
#include "update.h"

#define READ_MAX 2048u   // of one read of the socket
#define READ_BULK 32768u // and of one while it carries a push
#define WRITE_MAX 8192u  // of one write
#define LOG_MAX 8192u    // of one read of the log
#define OUT 16384u       // what waits to be written
#define STALL (120 * GC_SECOND)

struct conn {
    bool used, closing, logging, bulk;
    struct gc gc;
    uint8_t in[GC_REQUEST_BUFFER];
    // The conversation: the open of listen owns it.
    uint32_t fid_call, fid_data;
    uint32_t fid_auth, fid_log; // factotum's and the log's
    struct rpc read, write, auth, log;
    uint8_t out[OUT];
    size_t length, sent;
    uint64_t opened, write_since;
    uint8_t key[NOISE_KEY]; // the host's, once factotum has said
    bool has_key;
};

static struct conn conns[GP_SLOTS];
static struct gp_peer peers[GP_SLOTS];
static uint64_t accepted;

// The listener: one call at a time.
static struct {
    struct rpc rpc;
    bool busy; // from the first call to the failure that ends it
    uint32_t fid_owner, fid_call, fid_data, fid_remote;
    uint32_t fid_ctl; // the new call's, for as long as keepalive takes
    unsigned number;
} listener;

// trust and untrust: the write of the list, of which one runs at a time.
static struct {
    struct rpc rpc;
    struct conn *conn;
    uint64_t order; // of the connection that asked
    uint32_t fid;
    char text[GW_TRUST_TEXT_MAX];
} writing;

static unsigned index_of(const struct conn *c)
{
    return (unsigned)(c - conns);
}

unsigned conns_count(void)
{
    unsigned n = 0;
    for (unsigned i = 0; i < GP_SLOTS; i++)
        n += conns[i].used;
    return n;
}

static void refused(const char *why)
{
    gp_refused(&gate.refusals);
    gate.refused_for = why;
}

static void close_conn(struct conn *c)
{
    if (!c->used)
        return;
    transfer_closed(c);
    export_closed(c);
    c->used = false;
    update_closed(c);
    rpc_cancel(&c->read);
    rpc_cancel(&c->write);
    rpc_cancel(&c->auth);
    rpc_cancel(&c->log);
    gc_close(&c->gc);
    crypto_wipe(c->out, sizeof c->out);
    fid_clunk(&links[LINK_FACTOTUM], c->fid_auth);
    fid_clunk(&links[LINK_LOG], c->fid_log);
    fid_clunk(&links[LINK_NET], c->fid_data);
    fid_clunk(&links[LINK_NET], c->fid_call);
    c->fid_auth = c->fid_log = c->fid_data = c->fid_call = 0;
    peers[index_of(c)] = (struct gp_peer){};
}

// A connection that never opened a record is a refusal.
static void drop(struct conn *c, const char *why)
{
    if (!peers[index_of(c)].confirmed)
        refused(why);
    close_conn(c);
}

void conns_drop_all(void)
{
    for (unsigned i = 0; i < GP_SLOTS; i++)
        close_conn(&conns[i]);
    if (writing.rpc.busy) {
        rpc_cancel(&writing.rpc);
        fid_clunk(&links[LINK_NODE], writing.fid);
        gate.alone = false;
    }
}

void conns_close_key(const uint8_t key[NOISE_KEY], const struct conn *keep)
{
    for (unsigned i = 0; i < GP_SLOTS; i++) {
        struct conn *c = &conns[i];
        if (c != keep && c->used && c->has_key && !memcmp(c->key, key, NOISE_KEY))
            close_conn(c);
    }
}

// ---- output ----

static void log_next(struct conn *c);
static void flush(struct conn *c);

static void wrote(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct conn *c = r->ctx;
    if (result) {
        close_conn(c);
        return;
    }
    uint32_t n = reply->results.data[0].write->count;
    if (n > c->length - c->sent) {
        close_conn(c);
        return;
    }
    c->sent += n;
    memmove(c->out, c->out + c->sent, c->length - c->sent);
    c->length -= c->sent;
    c->sent = 0;
    if (!c->length && c->closing) {
        close_conn(c);
        return;
    }
    flush(c);
    if (c->used && c->logging)
        log_next(c);
    if (c->used)
        transfer_wrote(c);
    if (c->used)
        export_wrote(c);
    if (c->used && !c->length)
        update_drained(c);
}

static void flush(struct conn *c)
{
    if (!c->used || c->write.busy || c->sent >= c->length)
        return;
    size_t n = c->length - c->sent;
    struct node_builder *b = rpc_build();
    node_build_write(b, c->fid_data, 0, c->out + c->sent, n < WRITE_MAX ? n : WRITE_MAX,
                     NODE_IO_FLAGS_WAIT);
    c->write_since = gate_now();
    if (!rpc_send(&c->write, LINK_NET, 0, wrote, c))
        close_conn(c);
}

// Seals a record onto what waits. False: the connection is closed.
static bool record(struct conn *c, enum gw_type type, const void *body, size_t n)
{
    size_t k =
        gc_send(&c->gc, type, body, n, c->out + c->length, sizeof c->out - c->length, gate_now());
    if (!k) {
        close_conn(c);
        return false;
    }
    c->length += k;
    return true;
}

// The reply. One that refuses is the last the connection says.
static bool reply_with(struct conn *c, enum gp_status status, const char *text)
{
    uint8_t body[256];
    size_t n = gw_reply_build(body, sizeof body, status, text, strlen(text));
    c->closing |= status != GP_OK;
    return record(c, GW_REPLY, body, n);
}

static void answer(struct conn *c, enum gp_status status, const char *text)
{
    if (status == GP_OK)
        c->closing = true;
    if (reply_with(c, status, text))
        flush(c);
}

// ---- status ----

// The launcher's facts of the boot, what esp says of the disk, then gate's own.
void conn_status(struct conn *c, const char *boot, size_t boot_n, const char *esp, size_t esp_n)
{
    static char text[8192];
#if defined(__aarch64__)
    const char *arch = "arm64";
#else
    const char *arch = "amd64";
#endif
    size_t n =
        vx_snprintf(text, sizeof text, "%.*sarch=%s\ntrust=%u\nconnections=%u\n%.*snet: %s%s",
                    (int)boot_n, boot, arch, gate.trust.count, conns_count(), (int)esp_n, esp,
                    gate.net_status, gate.services);
    n = n < sizeof text ? n : sizeof text - 1;
    if (!reply_with(c, GP_OK, "") || !record(c, GW_DATA, text, n) || !record(c, GW_END, nullptr, 0))
        return;
    c->closing = true;
    flush(c);
}

// ---- log ----

static void logged(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct conn *c = r->ctx;
    if (result) {
        close_conn(c); // the log service went; the host asks again
        return;
    }
    size_t n = 0;
    const uint8_t *data = read_result(reply, r->ops - 1, &n);
    if (n && !record(c, GW_DATA, data, n))
        return;
    flush(c);
    if (c->used)
        log_next(c);
}

// The log is read only with room for what it may give (§6).
static void log_next(struct conn *c)
{
    if (c->log.busy || sizeof c->out - c->length < GW_PREFIX + 1 + LOG_MAX + CRYPTO_TAG + 64)
        return;
    struct node_builder *b = rpc_build();
    if (!c->fid_log) {
        c->fid_log = fid_new(&links[LINK_LOG]);
        if (!c->fid_log) {
            close_conn(c);
            return;
        }
        node_build_walk(b, 0, c->fid_log, "log");
    }
    node_build_read(b, c->fid_log, 0, LOG_MAX, NODE_IO_FLAGS_WAIT);
    if (!rpc_send(&c->log, LINK_LOG, 0, logged, c))
        close_conn(c);
}

// ---- trust and untrust ----

static void trust_written(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    gate.alone = false;
    fid_clunk(&links[LINK_NODE], writing.fid);
    struct conn *c = writing.conn;
    if (!c->used || peers[index_of(c)].order != writing.order)
        return;
    if (result)
        answer(c, GP_OK, "done, but the launcher did not take it: lost when gate restarts");
    else
        update_trust_written(c);
}

static void trust_op(struct conn *c, enum gc_op op, const struct gw_request *r)
{
    if (gate.alone) {
        answer(c, GP_BUSY, "another such operation is running");
        return;
    }
    struct gp_trust_change change = gp_trust(&gate.trust, op, r);
    if (!change.changed) {
        answer(c, change.status, change.text);
        return;
    }
    vx_print("gate: trust: %s %s", op == GC_OP_TRUST ? "set" : "removed",
             op == GC_OP_TRUST ? r->word[3] : r->word[1]);
    if (change.close)
        conns_close_key(change.key, c);
    size_t length = 0;
    writing.conn = c;
    writing.order = peers[index_of(c)].order;
    writing.fid = fid_new(&links[LINK_NODE]);
    bool ok =
        writing.fid && gw_trust_format(&gate.trust, writing.text, sizeof writing.text, &length);
    if (ok) {
        struct node_builder *b = rpc_build();
        node_build_walk(b, 0, writing.fid, "trust");
        node_build_write(b, writing.fid, 0, writing.text, length, 0);
        ok = rpc_send(&writing.rpc, LINK_NODE, gate_now() + CALL_WAIT, trust_written, nullptr);
    }
    if (ok) {
        gate.alone = true;
        return;
    }
    fid_clunk(&links[LINK_NODE], writing.fid);
    answer(c, GP_OK, "done, but the launcher did not take it: lost when gate restarts");
}

// ---- the request ----

static void request(struct conn *c, const struct gc_item *item)
{
    unsigned i = index_of(c);
    struct gw_request r;
    const struct gw_trust_entry *e = gw_trust_find(&gate.trust, c->key);
    if (!e || !(e->roles & (GW_ROLE_TERMINAL | GW_ROLE_ADMIN)) ||
        !gw_request_parse(&r, item->data, item->length)) {
        drop(c, "a request that is not one");
        return;
    }
    // A record has opened: the host has this handshake's keys.
    if (!gp_may_confirm(peers, GP_SLOTS, e->roles)) {
        answer(c, GP_BUSY, "too many connections");
        return;
    }
    peers[i].confirmed = true;
    peers[i].roles = e->roles;
    enum gc_op op;
    if (!gc_op_parse(&r, &op)) {
        bool later = !strcmp(r.word[0], "import");
        answer(c, later ? GP_NOT_BUILT : GP_BAD,
               later ? "not built yet" : "no such operation, or wrong arguments");
        return;
    }
    if (!gw_role_allows(e->roles, gc_op_info(op)->role)) {
        answer(c, GP_DENIED, "this key's role does not allow it");
        return;
    }
    switch (op) {
    case GC_OP_STATUS:
        update_status(c);
        return;
    case GC_OP_LOG:
        c->logging = true;
        if (reply_with(c, GP_OK, "")) {
            flush(c);
            if (c->used)
                log_next(c);
        }
        return;
    case GC_OP_PUSH:
    case GC_OP_RUN:
    case GC_OP_WARMBOOT:
        transfer_request(c, op, &r);
        return;
    case GC_OP_EXPORT:
        export_request(c, &r);
        return;
    case GC_OP_TRUST:
    case GC_OP_UNTRUST:
        trust_op(c, op, &r);
        return;
    default: {
        if (update_request(c, op, &r))
            return;
        char text[64];
        size_t n = vx_snprintf(text, sizeof text, "%s is not built yet", gc_op_info(op)->name);
        text[n < sizeof text ? n : sizeof text - 1] = '\0';
        answer(c, GP_NOT_BUILT, text);
    }
    }
}

// ---- factotum ----

static void handshake_answered(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct conn *c = r->ctx;
    size_t n = 0;
    const uint8_t *data = result ? nullptr : read_result(reply, 1, &n);
    if (result || n != AUTHIK_ACCEPT) {
        drop(c, "factotum did not answer a handshake");
        return;
    }
    uint8_t message2[NOISE_MESSAGE2];
    struct noise_transport keys;
    authik_take_accept(data, message2, &keys);
    gc_accept(&c->gc, message2, &keys, c->out, gate_now());
    crypto_wipe(&keys, sizeof keys);
    c->length = GW_PREFIX + NOISE_MESSAGE2;
    fid_clunk(&links[LINK_FACTOTUM], c->fid_auth);
    c->fid_auth = 0;
    flush(c);
}

// factotum has read message 1 and named the host: trust is judged before an
// answer exists (§3.3).
static void handshake_stepped(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct conn *c = r->ctx;
    size_t n = 0;
    const uint8_t *key = result ? nullptr : read_result(reply, 3, &n);
    if (result || n != NOISE_KEY) {
        drop(c, "a handshake that does not open");
        return;
    }
    memcpy(c->key, key, NOISE_KEY);
    c->has_key = true;
    // A key listed only as a server to import from is not let in.
    const struct gw_trust_entry *e = gw_trust_find(&gate.trust, c->key);
    if (!e || !(e->roles & (GW_ROLE_TERMINAL | GW_ROLE_ADMIN))) {
        drop(c, "a key that is not in the list");
        return;
    }
    uint8_t call[AUTHIK_WRITE_MAX];
    struct node_builder *b = rpc_build();
    node_build_write(b, c->fid_auth, 0, call, authik_build_accept(call), 0);
    node_build_read(b, c->fid_auth, 0, AUTHIK_ACCEPT, 0);
    if (!rpc_send(&c->auth, LINK_FACTOTUM, gate_now() + CALL_WAIT, handshake_answered, c))
        drop(c, "factotum is not there");
}

static void handshake(struct conn *c, const uint8_t *message1)
{
    uint8_t start[AUTHIK_WRITE_MAX], step[AUTHIK_WRITE_MAX];
    size_t s = authik_build_start(start, "server", GW_PROLOGUE, GW_PROLOGUE_LENGTH);
    size_t t = authik_build_step(step, message1);
    c->fid_auth = fid_new(&links[LINK_FACTOTUM]);
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, c->fid_auth, "auth");
    node_build_write(b, c->fid_auth, 0, start, s, 0);
    node_build_write(b, c->fid_auth, 0, step, t, 0);
    node_build_read(b, c->fid_auth, 0, NOISE_KEY, 0);
    if (!c->fid_auth ||
        !rpc_send(&c->auth, LINK_FACTOTUM, gate_now() + CALL_WAIT, handshake_stepped, c))
        drop(c, "factotum is not there");
}

// ---- input ----

static void input(struct conn *c, const uint8_t *data, size_t n)
{
    while (c->used && !c->closing) {
        struct gc_item item;
        enum gc_event event = gc_input(&c->gc, &data, &n, &item);
        switch (event) {
        case GC_MORE:
            return;
        case GC_MESSAGE1:
            handshake(c, item.data);
            break;
        case GC_REQUEST:
            request(c, &item);
            break;
        case GC_CLOSE:
            drop(c, item.why);
            return;
        case GC_DATA:
            if (!export_data(c, item.data, item.length) &&
                !update_data(c, item.data, item.length, false) &&
                !transfer_data(c, item.data, item.length)) {
                drop(c, "data nobody asked for");
                return;
            }
            break;
        case GC_END:
            if (!export_end(c) && !update_data(c, item.data, 0, true) && !transfer_end(c)) {
                drop(c, "data nobody asked for");
                return;
            }
            break;
        default:
            drop(c, "a record out of place");
            return;
        }
    }
}

static void read_next(struct conn *c);

static bool may_read(const struct conn *c)
{
    return !update_paused(c) && transfer_may_read(c) && export_may_read(c);
}

static void received(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct conn *c = r->ctx;
    size_t n = 0;
    const uint8_t *data = result ? nullptr : read_result(reply, 0, &n);
    if (result || !n) {
        drop(c, "closed before a request");
        return;
    }
    input(c, data, n);
    if (c->used && may_read(c))
        read_next(c);
}

static void read_next(struct conn *c)
{
    if (c->read.busy)
        return;
    struct node_builder *b = rpc_build();
    node_build_read(b, c->fid_data, 0, update_read_max(c, c->bulk ? READ_BULK : READ_MAX),
                    NODE_IO_FLAGS_WAIT);
    if (!rpc_send(&c->read, LINK_NET, 0, received, c))
        close_conn(c);
}

// ---- for push.c and update.c ----

unsigned conn_index(const struct conn *c)
{
    return index_of(c);
}

void conn_final(struct conn *c, enum gp_status status, const char *text)
{
    answer(c, status, text);
}

bool conn_reply(struct conn *c, enum gp_status status, const char *text)
{
    return reply_with(c, status, text);
}

bool conn_record(struct conn *c, enum gw_type type, const void *body, size_t n)
{
    return record(c, type, body, n);
}

void conn_send(struct conn *c)
{
    flush(c);
}

// Unlike conn_final, an OK reply does not end the connection.
void conn_answer(struct conn *c, enum gp_status status, const char *text)
{
    if (reply_with(c, status, text))
        flush(c);
}

void conn_last(struct conn *c)
{
    c->closing = true;
}

bool conn_room(const struct conn *c, size_t n)
{
    return sizeof c->out - c->length >= n;
}

void conn_expect_data(struct conn *c, uint8_t *buffer, size_t capacity)
{
    c->bulk = true;
    gc_buffer(&c->gc, buffer, capacity);
}

void conn_abort(struct conn *c)
{
    close_conn(c);
}

void conn_read_more(struct conn *c)
{
    if (c->used && may_read(c))
        read_next(c);
}

// ---- the listener ----

static void take_next(void);

static void listener_failed(void)
{
    struct link *net = &links[LINK_NET];
    fid_clunk(net, listener.fid_call);
    fid_clunk(net, listener.fid_data);
    fid_clunk(net, listener.fid_remote);
    fid_clunk(net, listener.fid_owner);
    fid_clunk(net, listener.fid_ctl);
    listener.fid_owner = listener.fid_call = listener.fid_data = listener.fid_remote = 0;
    listener.fid_ctl = 0;
    listener.busy = false;
    gate.listening = false;
}

void listener_drop(void)
{
    rpc_cancel(&listener.rpc);
    listener.fid_owner = listener.fid_call = listener.fid_data = listener.fid_remote = 0;
    listener.fid_ctl = 0;
    listener.busy = false;
    gate.listening = false;
}

bool listener_idle(void)
{
    return !listener.busy;
}

static bool number(const uint8_t *text, size_t n, unsigned *out)
{
    unsigned v = 0;
    size_t i = 0;
    while (i < n && text[i] >= '0' && text[i] <= '9' && v < 100000)
        v = v * 10 + (unsigned)(text[i++] - '0');
    *out = v;
    return i > 0;
}

static void path(char out[32], unsigned n, const char *name)
{
    size_t k = vx_snprintf(out, 32, "tcp/%u/%s", n, name);
    out[k < 32 ? k : 31] = '\0';
}

// A new call: net's conversation, and where it is from.
static void met(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    struct link *net = &links[LINK_NET];
    size_t n = 0;
    uint64_t source = 0;
    const uint8_t *remote = result ? nullptr : read_result(reply, 2, &n);
    fid_clunk(net, listener.fid_remote);
    fid_clunk(net, listener.fid_ctl);
    listener.fid_remote = listener.fid_ctl = 0;
    if (result || !gp_source((const char *)remote, n, &source)) {
        // It was reset before it was looked at.
        fid_clunk(net, listener.fid_data);
        fid_clunk(net, listener.fid_call);
        listener.fid_data = listener.fid_call = 0;
        take_next();
        return;
    }
    int evicted = gp_evict(peers, GP_SLOTS, source);
    if (evicted >= 0)
        drop(&conns[evicted], "too many unopened connections");
    struct conn *c = nullptr;
    for (unsigned i = 0; i < GP_SLOTS && !c; i++) {
        if (!conns[i].used)
            c = &conns[i];
    }
    if (c) {
        uint64_t now = gate_now();
        c->used = true;
        c->closing = c->logging = c->has_key = c->bulk = false;
        c->length = c->sent = 0;
        c->opened = now;
        c->fid_call = listener.fid_call;
        c->fid_data = listener.fid_data;
        listener.fid_call = listener.fid_data = 0;
        gc_node(&c->gc, c->in, sizeof c->in, now);
        peers[index_of(c)] = (struct gp_peer){.used = true, .source = source, .order = ++accepted};
        read_next(c);
    } else {
        fid_clunk(net, listener.fid_data);
        fid_clunk(net, listener.fid_call);
        listener.fid_data = listener.fid_call = 0;
        refused("no room");
    }
    take_next();
}

static void called(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    size_t n = 0;
    unsigned m = 0;
    const uint8_t *text = result ? nullptr : read_result(reply, 1, &n);
    if (result || !number(text, n, &m)) {
        listener_failed();
        return;
    }
    struct link *net = &links[LINK_NET];
    listener.fid_data = fid_new(net);
    listener.fid_remote = fid_new(net);
    listener.fid_ctl = fid_new(net);
    char data[32], remote[32], ctl[32];
    path(ctl, m, "ctl");
    path(data, m, "data");
    path(remote, m, "remote");
    if (!listener.fid_data || !listener.fid_remote || !listener.fid_ctl) { // 0 is the root's
        listener_failed();
        return;
    }
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, listener.fid_data, data);
    node_build_walk(b, 0, listener.fid_remote, remote);
    node_build_read(b, listener.fid_remote, 0, 64, 0);
    // A peer that has gone is noticed (services §2.4).
    node_build_walk(b, 0, listener.fid_ctl, ctl);
    node_build_write(b, listener.fid_ctl, 0, "keepalive", 9, 0);
    if (!rpc_send(&listener.rpc, LINK_NET, gate_now() + CALL_WAIT, met, nullptr))
        listener_failed();
}

static void take_next(void)
{
    char name[32];
    path(name, listener.number, "listen");
    listener.fid_call = fid_new(&links[LINK_NET]);
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, listener.fid_call, name);
    node_build_read(b, listener.fid_call, 0, 15, NODE_IO_FLAGS_WAIT);
    if (!listener.fid_call || !rpc_send(&listener.rpc, LINK_NET, 0, called, nullptr))
        listener_failed();
}

static void announced(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    (void)reply;
    fid_clunk(&links[LINK_NET], listener.fid_data);
    listener.fid_data = 0;
    if (result) {
        listener_failed(); // no interface yet, perhaps: it is tried again
        return;
    }
    gate.listening = true;
    vx_print("gate: listening on port %u, %u trusted keys", GW_PORT, gate.trust.count);
    take_next();
}

static void cloned(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)r;
    size_t n = 0;
    const uint8_t *text = result ? nullptr : read_result(reply, 1, &n);
    if (result || !number(text, n, &listener.number)) {
        listener_failed();
        return;
    }
    static const char announce[] = "announce *!17019";
    static_assert(GW_PORT == 17019);
    char ctl[32];
    path(ctl, listener.number, "ctl");
    listener.fid_data = fid_new(&links[LINK_NET]); // the ctl's, for now
    if (!listener.fid_data) {
        listener_failed();
        return;
    }
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, listener.fid_data, ctl);
    node_build_write(b, listener.fid_data, 0, announce, sizeof announce - 1, 0);
    if (!rpc_send(&listener.rpc, LINK_NET, gate_now() + CALL_WAIT, announced, nullptr))
        listener_failed();
}

void listener_start(void)
{
    listener.busy = true;
    listener.fid_owner = fid_new(&links[LINK_NET]);
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, listener.fid_owner, "tcp/clone");
    node_build_read(b, listener.fid_owner, 0, 15, 0);
    if (!listener.fid_owner ||
        !rpc_send(&listener.rpc, LINK_NET, gate_now() + CALL_WAIT, cloned, nullptr))
        listener_failed();
}

// ---- time ----

void conns_tick(uint64_t now)
{
    for (unsigned i = 0; i < GP_SLOTS; i++) {
        struct conn *c = &conns[i];
        if (!c->used)
            continue;
        if (now - c->opened >= GP_AGE_MAX || (c->write.busy && now - c->write_since >= STALL)) {
            close_conn(c);
            continue;
        }
        const char *why = gc_expired(&c->gc, now);
        if (why) {
            drop(c, why);
            continue;
        }
        if (c->write.busy)
            continue;
        size_t n = gc_control(&c->gc, c->out + c->length, sizeof c->out - c->length, now);
        if (n) {
            c->length += n;
            flush(c);
        }
    }
}

uint64_t conns_deadline(void)
{
    uint64_t next = GC_NEVER;
    for (unsigned i = 0; i < GP_SLOTS; i++) {
        const struct conn *c = &conns[i];
        if (!c->used)
            continue;
        uint64_t at = c->opened + GP_AGE_MAX;
        if (c->write.busy && c->write_since + STALL < at)
            at = c->write_since + STALL;
        // With a write in flight there is nothing to ping or pong with.
        bool open = c->gc.state == GC_RUNNING;
        if ((!open || !c->write.busy) && gc_deadline(&c->gc) < at)
            at = gc_deadline(&c->gc);
        next = at < next ? at : next;
    }
    return next;
}
