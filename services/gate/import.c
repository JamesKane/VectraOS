// SPDX-License-Identifier: BSD-2-Clause
// An import is a connection of gate's own making: net dials, factotum is the
// initiator of the handshake (the node's key never comes here), and what comes
// after is 9P2000 in data records, spoken by lib/nineclient and shown as a
// directory by lib/nineimport.
//
// The peer is believed for one thing: that it holds the key the trust list names
// for this import. What it then says is untrusted.
#include <nineimport/nineimport.h>
#include "import.h"

#define IMPORTS 4
#define DIAL_WAIT (10 * GC_SECOND) // to connect, and to hear each answer
#define REDIAL GC_SECOND           // after a loss (services §4.3)
#define STALL (30 * GC_SECOND)     // a write the peer does not take
#define IN (16u * 1024)            // of one record from the peer
#define OUT (2 * (NC_MSIZE + 64u)) // what waits to be written
#define SOCKET_READ 4096u
#define ADDRESS_MAX 64u

enum state : uint8_t { DIALING, READY, LOST };

struct import {
    bool used, gone; // gone: unimported, to be torn down by the next tick
    bool ever;       // it has been ready: a loss is dialled again
    bool open;       // there is a connection, or one being made
    uint32_t gen;
    enum state state;
    char name[GW_NAME_MAX + 1], tree[GW_NAME_MAX + 1], address[ADDRESS_MAX];
    uint8_t key[NOISE_KEY];
    struct ni *ni;

    uint32_t fid_call, fid_ctl, fid_data, fid_auth;
    unsigned number; // of net's conversation
    struct rpc step, read, write;
    struct gc gc;
    bool speaking; // gc has begun
    uint64_t retry_at, write_since;
    size_t length, have;
    uint8_t in[IN], out[OUT], stream[IN + NC_MSIZE];
    struct nc nc;
};

static struct import *imports[IMPORTS]; // made when first used, and kept
static struct treenode *dir, *ctl;

// The writes of `ctl` that wait for an import to be there.
static struct waiting {
    struct waiting *next;
    bool pending, done;
    unsigned slot;
    uint32_t gen;
    int32_t result;
    size_t length;
    char command[160];
} *writers;

static unsigned slot_of(const struct import *m)
{
    unsigned i = 0;
    while (imports[i] != m)
        i++;
    return i;
}

static void resolve(const struct import *m, int32_t result)
{
    unsigned slot = slot_of(m);
    bool any = false;
    for (struct waiting *w = writers; w; w = w->next) {
        if (w->pending && !w->done && w->slot == slot && w->gen == m->gen) {
            w->done = any = true;
            w->result = result;
        }
    }
    if (any)
        nodetree_ready_node(ctl);
}

// The key of the entry `name` that may be imported from, or null.
static const uint8_t *key_of(const char *name)
{
    for (unsigned i = 0; i < gate.trust.count; i++) {
        const struct gw_trust_entry *e = &gate.trust.entry[i];
        if ((e->roles & GW_ROLE_SERVER) && !strcmp(e->name, name))
            return e->key;
    }
    return nullptr;
}

// ---- the end of a connection ----

static void hang_up(struct import *m)
{
    m->open = false;
    rpc_cancel(&m->step);
    rpc_cancel(&m->read);
    rpc_cancel(&m->write);
    if (m->speaking)
        gc_close(&m->gc);
    m->speaking = false;
    fid_clunk(&links[LINK_FACTOTUM], m->fid_auth);
    fid_clunk(&links[LINK_NET], m->fid_ctl);
    fid_clunk(&links[LINK_NET], m->fid_data);
    fid_clunk(&links[LINK_NET], m->fid_call);
    m->fid_auth = m->fid_ctl = m->fid_data = m->fid_call = 0;
    m->length = m->have = 0;
    crypto_wipe(m->in, sizeof m->in);
    crypto_wipe(m->out, sizeof m->out);
}

static void discard(struct import *m, int32_t result)
{
    hang_up(m);
    ni_remove(m->ni);
    m->ni = nullptr;
    resolve(m, result);
    m->used = false;
}

// The connection failed or is gone. Before it was ever there, the import is
// over and its name free.
static void lose(struct import *m, int32_t result, const char *why)
{
    if (!m->used || !m->open)
        return;
    vx_print("gate: import %s: %s", m->name, why);
    if (!m->ever) {
        discard(m, result);
        return;
    }
    hang_up(m);
    m->state = LOST;
    m->retry_at = gate_now() + REDIAL;
    ni_lost(m->ni);
}

// ---- output ----

static void wrote(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct import *m = r->ctx;
    uint32_t n = result ? 0 : reply->results.data[0].write->count;
    if (result || n > m->length) {
        lose(m, NODE_ERROR_IO, "the connection broke");
        return;
    }
    memmove(m->out, m->out + n, m->length - n);
    m->length -= n;
}

static void flush(struct import *m)
{
    if (!m->open || m->write.busy || !m->length)
        return;
    struct node_builder *b = rpc_build();
    node_build_write(b, m->fid_data, 0, m->out, m->length < SOCKET_READ ? m->length : SOCKET_READ,
                     NODE_IO_FLAGS_WAIT);
    m->write_since = gate_now();
    if (!rpc_send(&m->write, LINK_NET, 0, wrote, m))
        lose(m, NODE_ERROR_IO, "the connection broke");
}

// The 9P messages there are to send, as far as there is room.
static void pump(struct import *m)
{
    static uint8_t message[NC_MSIZE];
    while (m->open && m->speaking && m->gc.state == GC_RUNNING &&
           sizeof m->out - m->length >= sizeof message + 64) {
        size_t n = nc_next(&m->nc, message);
        if (!n)
            break;
        size_t k = gc_send(&m->gc, GW_DATA, message, n, m->out + m->length,
                           sizeof m->out - m->length, gate_now());
        if (!k) {
            lose(m, NODE_ERROR_IO, "a record could not be sent");
            return;
        }
        m->length += k;
    }
    if (m->open && nc_broken(&m->nc)) {
        lose(m, NODE_ERROR_IO, "the peer's messages are too small for a request");
        return;
    }
    flush(m);
}

// ---- the handshake's end ----

static void keyed(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct import *m = r->ctx;
    size_t n = 0;
    const uint8_t *data = result ? nullptr : read_result(reply, 1, &n);
    fid_clunk(&links[LINK_FACTOTUM], m->fid_auth);
    m->fid_auth = 0;
    if (result || n != AUTHIK_KEYS) {
        // Only the holder of the named key could have made message 2.
        lose(m, NODE_ERROR_DENIED, "the peer does not hold the key named for it");
        return;
    }
    struct noise_transport keys;
    authik_take_keys(data, &keys);
    gc_keys(&m->gc, &keys);
    crypto_wipe(&keys, sizeof keys);
    const char *const words[] = {"export", m->tree};
    uint8_t body[128];
    size_t length = gw_request_build(body, sizeof body, words, 2);
    size_t k = gc_send(&m->gc, GW_REQUEST, body, length, m->out + m->length,
                       sizeof m->out - m->length, gate_now());
    if (!length || !k) {
        lose(m, NODE_ERROR_IO, "the request could not be sent");
        return;
    }
    m->length += k;
    flush(m);
}

static void second_message(struct import *m, const uint8_t *message2)
{
    uint8_t call[AUTHIK_WRITE_MAX];
    struct node_builder *b = rpc_build();
    node_build_write(b, m->fid_auth, 0, call, authik_build_answer(call, message2), 0);
    node_build_read(b, m->fid_auth, 0, AUTHIK_KEYS, 0);
    if (!rpc_send(&m->step, LINK_FACTOTUM, gate_now() + CALL_WAIT, keyed, m))
        lose(m, NODE_ERROR_IO, "factotum is not there");
}

// ---- input ----

// The peer's 9P bytes, message by message.
static void served(struct import *m, const uint8_t *data, size_t n)
{
    if (n > sizeof m->stream - m->have) {
        lose(m, NODE_ERROR_IO, "too much at once");
        return;
    }
    memcpy(m->stream + m->have, data, n);
    m->have += n;
    while (m->open) {
        int64_t k = ninep_frame(m->stream, m->have, NC_MSIZE);
        if (!k)
            return;
        struct nc_done done;
        enum nc_result r = k < 0 ? NC_BROKEN : nc_receive(&m->nc, m->stream, (size_t)k, &done);
        if (r == NC_BROKEN) {
            lose(m, NODE_ERROR_IO, "the peer does not speak 9P as a server does");
            return;
        }
        if (r == NC_ATTACHED) {
            m->state = READY;
            m->ever = true;
            vx_print("gate: import %s: ready", m->name);
            ni_connected(m->ni, &m->nc);
            resolve(m, 0);
        } else if (r == NC_DONE) {
            ni_done(m->ni, &done); // done's bytes are in the stream until here
        }
        m->have -= (size_t)k;
        memmove(m->stream, m->stream + k, m->have);
    }
}

static void input(struct import *m, const uint8_t *data, size_t n)
{
    while (m->open) {
        struct gc_item item;
        switch (gc_input(&m->gc, &data, &n, &item)) {
        case GC_MORE:
            return;
        case GC_MESSAGE2:
            second_message(m, item.data);
            break;
        case GC_REPLY:
            if (item.status) {
                lose(m, NODE_ERROR_NOT_FOUND, "the peer does not give that tree");
                return;
            }
            nc_init(&m->nc);
            break;
        case GC_DATA:
            served(m, item.data, item.length);
            break;
        case GC_CLOSE:
            lose(m, NODE_ERROR_IO, item.why);
            return;
        default:
            lose(m, NODE_ERROR_IO, "the peer ended the tree");
            return;
        }
    }
}

static void read_next(struct import *m);

static void received(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct import *m = r->ctx;
    size_t n = 0;
    const uint8_t *data = result ? nullptr : read_result(reply, 0, &n);
    if (result || !n) {
        // A peer that does not know this node says nothing and closes.
        lose(m, NODE_ERROR_DENIED, "the peer closed the connection");
        return;
    }
    // The reply's bytes are gate's one buffer, which a retried call may use.
    static uint8_t bytes[SOCKET_READ];
    n = n < sizeof bytes ? n : sizeof bytes;
    memcpy(bytes, data, n);
    input(m, bytes, n);
    if (m->open)
        read_next(m);
}

static void read_next(struct import *m)
{
    struct node_builder *b = rpc_build();
    node_build_read(b, m->fid_data, 0, SOCKET_READ, NODE_IO_FLAGS_WAIT);
    if (!rpc_send(&m->read, LINK_NET, 0, received, m))
        lose(m, NODE_ERROR_IO, "the connection broke");
}

// ---- dialling ----

static void first_message(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct import *m = r->ctx;
    size_t n = 0;
    const uint8_t *data = result ? nullptr : read_result(reply, 3, &n);
    if (result || n != NOISE_MESSAGE1) {
        lose(m, NODE_ERROR_IO, "factotum did not begin a handshake");
        return;
    }
    gc_dial(&m->gc, m->in, sizeof m->in, data, m->out, gate_now());
    m->speaking = true;
    m->length = GW_PREFIX + NOISE_MESSAGE1;
    flush(m);
    if (m->open)
        read_next(m);
}

static void path(char out[32], unsigned n, const char *name)
{
    size_t k = vx_snprintf(out, 32, "tcp/%u/%s", n, name);
    out[k < 32 ? k : 31] = '\0';
}

// The conversation is open: factotum is asked for message 1.
static void walked(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct import *m = r->ctx;
    (void)reply;
    m->fid_auth = result ? 0 : fid_new(&links[LINK_FACTOTUM]);
    if (!m->fid_auth) {
        lose(m, NODE_ERROR_IO, "no room to dial");
        return;
    }
    uint8_t start[AUTHIK_WRITE_MAX], step[AUTHIK_WRITE_MAX];
    size_t s = authik_build_dial(start, m->key, GW_PROLOGUE, GW_PROLOGUE_LENGTH);
    size_t t = authik_build_first(step);
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, m->fid_auth, "auth");
    node_build_write(b, m->fid_auth, 0, start, s, 0);
    node_build_write(b, m->fid_auth, 0, step, t, 0);
    node_build_read(b, m->fid_auth, 0, NOISE_MESSAGE1, 0);
    if (!rpc_send(&m->step, LINK_FACTOTUM, gate_now() + CALL_WAIT, first_message, m))
        lose(m, NODE_ERROR_IO, "factotum is not there");
}

static void connected(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct import *m = r->ctx;
    (void)reply;
    fid_clunk(&links[LINK_NET], m->fid_ctl);
    m->fid_ctl = 0;
    if (result) {
        lose(m, NODE_ERROR_IO, "the peer could not be reached");
        return;
    }
    m->fid_data = fid_new(&links[LINK_NET]);
    char data[32];
    path(data, m->number, "data");
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, m->fid_data, data);
    if (!m->fid_data || !rpc_send(&m->step, LINK_NET, gate_now() + CALL_WAIT, walked, m))
        lose(m, NODE_ERROR_IO, "no room to dial");
}

static void cloned(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct import *m = r->ctx;
    size_t n = 0;
    const uint8_t *text = result ? nullptr : read_result(reply, 1, &n);
    unsigned number = 0;
    size_t i = 0;
    while (text && i < n && text[i] >= '0' && text[i] <= '9' && number < 100000)
        number = number * 10 + (unsigned)(text[i++] - '0');
    m->fid_ctl = i ? fid_new(&links[LINK_NET]) : 0;
    if (!m->fid_ctl) {
        lose(m, NODE_ERROR_IO, "net gave no conversation");
        return;
    }
    m->number = number;
    char at[32], command[ADDRESS_MAX + 16];
    path(at, number, "ctl");
    size_t k = vx_snprintf(command, sizeof command, "connect %s", m->address);
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, m->fid_ctl, at);
    // Held until it is connected or is not.
    node_build_write(b, m->fid_ctl, 0, command, k, NODE_IO_FLAGS_WAIT);
    // A peer that has gone is noticed (services §2.4).
    node_build_write(b, m->fid_ctl, 0, "keepalive", 9, 0);
    if (!rpc_send(&m->step, LINK_NET, gate_now() + DIAL_WAIT, connected, m))
        lose(m, NODE_ERROR_IO, "net is not there");
}

static void dial(struct import *m)
{
    m->open = true;
    m->speaking = false;
    m->state = DIALING;
    // Judged at each dial: what was trusted may not be now.
    const uint8_t *key = key_of(m->name);
    if (!key) {
        lose(m, NODE_ERROR_DENIED, "no key of role server has this name");
        return;
    }
    memcpy(m->key, key, NOISE_KEY);
    nc_init(&m->nc);
    m->fid_call = fid_new(&links[LINK_NET]);
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, m->fid_call, "tcp/clone");
    node_build_read(b, m->fid_call, 0, 15, 0);
    if (!m->fid_call || !rpc_send(&m->step, LINK_NET, gate_now() + CALL_WAIT, cloned, m))
        lose(m, NODE_ERROR_IO, "net is not there");
}

// ---- time ----

static void tick(struct import *m, uint64_t now)
{
    if (m->gone) {
        discard(m, NODE_ERROR_DISCONNECTED);
        return;
    }
    if (!m->open) {
        if (now >= m->retry_at) {
            if (links[LINK_NET].up && links[LINK_FACTOTUM].up)
                dial(m);
            else
                m->retry_at = now + REDIAL;
        }
        return;
    }
    const uint8_t *key = key_of(m->name);
    if (!key || memcmp(key, m->key, NOISE_KEY)) {
        lose(m, NODE_ERROR_DENIED, "its key is no longer trusted");
        return;
    }
    if (!m->speaking)
        return; // each step has its call's deadline
    const char *why = gc_expired(&m->gc, now);
    if (why) {
        m->speaking = false;
        lose(m, NODE_ERROR_IO, why);
        return;
    }
    uint64_t since = nc_since(&m->nc, now);
    if (m->gc.state == GC_RUNNING && since <= now && now - since >= DIAL_WAIT) {
        lose(m, NODE_ERROR_IO, "the peer does not answer");
        return;
    }
    if (m->write.busy && now - m->write_since >= STALL) {
        lose(m, NODE_ERROR_IO, "the peer takes nothing");
        return;
    }
    pump(m);
    if (m->open && !m->write.busy && sizeof m->out - m->length >= GC_CONTROL) {
        size_t n = gc_control(&m->gc, m->out + m->length, sizeof m->out - m->length, now);
        m->length += n;
        if (n)
            flush(m);
    }
}

void imports_tick(uint64_t now)
{
    for (unsigned i = 0; i < IMPORTS; i++) {
        if (imports[i] && imports[i]->used)
            tick(imports[i], now);
    }
}

uint64_t imports_deadline(void)
{
    uint64_t next = GC_NEVER;
    for (unsigned i = 0; i < IMPORTS; i++) {
        const struct import *m = imports[i];
        if (!m || !m->used)
            continue;
        uint64_t at = GC_NEVER;
        if (m->gone)
            at = 1;
        else if (!m->open)
            at = m->retry_at;
        else if (m->speaking) {
            at = m->write.busy ? m->write_since + STALL : gc_deadline(&m->gc);
            uint64_t since = nc_since(&imports[i]->nc, gate_now());
            if (m->gc.state == GC_RUNNING && since != UINT64_MAX && since + DIAL_WAIT < at)
                at = since + DIAL_WAIT;
        }
        next = at < next ? at : next;
    }
    return next;
}

void imports_drop(void)
{
    for (unsigned i = 0; i < IMPORTS; i++) {
        struct import *m = imports[i];
        if (m && m->used)
            lose(m, NODE_ERROR_DISCONNECTED, "a service it dials through is gone");
    }
}

void imports_status(struct nodetree_text *out)
{
    static const char *const states[] = {"dialing", "ready", "lost"};
    for (unsigned i = 0; i < IMPORTS; i++) {
        const struct import *m = imports[i];
        if (m && m->used && !m->gone)
            nodetree_printf(out, "import %s %s tree=%s %s\n", m->name, m->address, m->tree,
                            states[m->state]);
    }
}

// ---- ctl ----

// [tcp!]host[!port], the host and port literal numbers, into net's "host!port".
static bool address_of(const char *s, size_t n, char out[ADDRESS_MAX])
{
    if (n > 4 && !memcmp(s, "tcp!", 4))
        s += 4, n -= 4;
    size_t host = 0;
    while (host < n && s[host] != '!') {
        char c = s[host];
        bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') ||
                  c == '.' || c == ':';
        if (!ok)
            return false;
        host++;
    }
    uint32_t port = host < n ? 0 : GW_PORT;
    for (size_t i = host + 1; i < n; i++) {
        if (s[i] < '0' || s[i] > '9' || port > 65535)
            return false;
        port = port * 10 + (uint32_t)(s[i] - '0');
    }
    if (!host || host > 45 || !port || port > 65535)
        return false;
    size_t k = vx_snprintf(out, ADDRESS_MAX, "%.*s!%u", (int)host, s, port);
    return k < ADDRESS_MAX;
}

static struct import *find(const char *name, size_t n)
{
    for (unsigned i = 0; i < IMPORTS; i++) {
        struct import *m = imports[i];
        if (m && m->used && !m->gone && strlen(m->name) == n && !memcmp(m->name, name, n))
            return m;
    }
    return nullptr;
}

static void kicked(void *ctx)
{
    (void)ctx; // the loop sends after each step: nothing to do here
}

// NODE_OK: begun, and *slot and *gen say which to wait for.
static enum node_error begin(const char *const *word, const size_t *length, unsigned count,
                             unsigned *slot, uint32_t *gen)
{
    const char *name = word[2], *tree = count == 4 ? word[3] : word[2];
    size_t name_n = length[2], tree_n = count == 4 ? length[3] : length[2];
    char address[ADDRESS_MAX];
    if (!gw_name_valid(name, name_n) || !gw_name_valid(tree, tree_n) ||
        !address_of(word[1], length[1], address))
        return NODE_ERROR_INVALID;
    if (find(name, name_n))
        return NODE_ERROR_EXISTS;
    unsigned i = 0;
    while (i < IMPORTS && imports[i] && imports[i]->used)
        i++;
    if (i == IMPORTS || (!imports[i] && !(imports[i] = vx_alloc(sizeof *imports[i]))))
        return NODE_ERROR_NO_SPACE;
    struct import *m = imports[i];
    uint32_t next = m->gen + 1;
    memset(m, 0, sizeof *m);
    m->gen = next;
    memcpy(m->name, name, name_n);
    memcpy(m->tree, tree, tree_n);
    memcpy(m->address, address, sizeof address);
    if (!key_of(m->name)) {
        vx_print("gate: import %s: no key of role server has this name", m->name);
        return NODE_ERROR_DENIED;
    }
    const struct ni_config config = {.heap = nodeserve_heap, .kick = kicked};
    m->ni = ni_new(&config, gate.tree, dir, m->name);
    if (!m->ni)
        return NODE_ERROR_EXISTS;
    m->used = true;
    m->retry_at = 0; // the next tick dials
    vx_print("gate: import %s from %s", m->name, m->address);
    *slot = i;
    *gen = m->gen;
    return NODE_OK;
}

static enum node_error command(struct waiting *w, const char *text, size_t n)
{
    const char *word[4] = {};
    size_t length[4] = {};
    unsigned count = 0;
    for (size_t at = 0; at < n;) {
        if (text[at] == ' ') {
            at++;
            continue;
        }
        if (count == 4 || !text[at])
            return NODE_ERROR_INVALID;
        word[count] = text + at;
        while (at < n && text[at] != ' ' && text[at])
            at++;
        length[count] = (size_t)(text + at - word[count]);
        count++;
    }
    if (count == 2 && length[0] == 8 && !memcmp(word[0], "unimport", 8)) {
        struct import *m = find(word[1], length[1]);
        if (!m)
            return NODE_ERROR_NOT_FOUND;
        vx_print("gate: unimport %s", m->name);
        m->gone = true; // the next tick: this may be inside one of its calls
        return NODE_OK;
    }
    if (count < 3 || length[0] != 6 || memcmp(word[0], "import", 6))
        return NODE_ERROR_INVALID;
    enum node_error e = begin(word, length, count, &w->slot, &w->gen);
    if (e)
        return e;
    w->pending = true;
    w->done = false;
    return NODETREE_PENDING;
}

static enum node_error ctl_open(void *ctx, void **open)
{
    (void)ctx;
    struct waiting *w = vx_alloc(sizeof *w);
    if (!w)
        return NODE_ERROR_NO_SPACE;
    w->next = writers;
    writers = w;
    *open = w;
    return NODE_OK;
}

static void ctl_close(void *ctx, void *open)
{
    (void)ctx;
    struct waiting **at = &writers;
    while (*at != open)
        at = &(*at)->next;
    *at = (*at)->next;
    vx_free(open);
}

static enum node_error ctl_write(void *ctx, void *open, uint64_t offset, const uint8_t *data,
                                 uint32_t size, uint32_t *count)
{
    (void)ctx;
    (void)offset; // each write is one command
    struct waiting *w = open;
    struct nodetree_session *who = nodetree_caller(gate.tree);
    *count = 0;
    size_t n = size && data[size - 1] == '\n' ? size - 1 : size;
    // The launcher's grant records, on the endpoint itself.
    if (!nodetree_session_grant(who)) {
        enum node_error e = nodeserve_command(&gate.serve, (const char *)data, n);
        *count = e ? 0 : size;
        return e;
    }
    if (!nodeserve_has_word(&gate.serve, who, "admin"))
        return NODE_ERROR_DENIED;
    if (w->pending) {
        // A held write tried again; another on this open is refused.
        if (n != w->length || memcmp(w->command, data, n))
            return NODE_ERROR_INVALID;
        if (!w->done)
            return NODETREE_PENDING;
        w->pending = false;
        *count = w->result ? 0 : size;
        return (enum node_error)w->result;
    }
    if (!n || n > sizeof w->command)
        return NODE_ERROR_INVALID;
    memcpy(w->command, data, n); // judged and acted on as one copy
    w->length = n;
    enum node_error e = command(w, w->command, n);
    *count = e ? 0 : size;
    return e;
}

static const struct nodetree_file_ops ctl_ops = {
    .open = ctl_open, .close = ctl_close, .write = ctl_write};

void import_init(struct treenode *root)
{
    dir = nodetree_add_dir(root, "n");
    ctl = nodetree_add_file(root, "ctl", &ctl_ops, nullptr);
    if (!dir || !ctl)
        vx_exits(2, "gate: no memory");
    nodetree_set_rights(dir, NODE_RIGHTS_READ);
}
