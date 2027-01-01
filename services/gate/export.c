// SPDX-License-Identifier: BSD-2-Clause
// The node calls behind an export. lib/nineexport speaks 9P and says which to
// make; one is in flight a connection, and the next message is taken when it is
// answered.
#include <nineexport/nineexport.h>
#include "export.h"

#define SERVING 4               // exports served at once
#define STREAM (56u * 1024)     // of the host's bytes, not yet served
#define RECORD (NX_MSIZE + 64u) // of one record from the host
#define REPLY_RECORD (NX_MSIZE + 64u)

static struct export {
    char mount[8 + GW_NAME_MAX + 1]; // "/export/<name>"
} exports[EXPORTS];
static unsigned export_count;

static struct serving {
    struct conn *conn;
    struct link *link;
    struct rpc rpc;
    enum nx_call asked;
    bool open; // the root is there and the reply has gone
    uint32_t root;
    struct nx nx;
    size_t have;
    uint8_t stream[STREAM], record[RECORD];
} serving[SERVING];

static struct serving *of(const struct conn *c)
{
    for (unsigned i = 0; i < SERVING; i++) {
        if (serving[i].conn == c)
            return &serving[i];
    }
    return nullptr;
}

void export_init(struct ns *ns)
{
    static struct ns_member member[16];
    uint32_t members = ns_members(ns, member, 16);
    for (uint32_t i = 0; i < members && i < 16; i++) {
        const char *path = member[i].path;
        if (strncmp(path, "/export/", 8) != 0)
            continue;
        size_t n = strlen(path + 8);
        // A badge confined to what is exported: gate walks no further down.
        if (export_count == EXPORTS || !gw_name_valid(path + 8, n) || *member[i].subpath) {
            vx_print("gate: not exported: %s", path);
            continue;
        }
        struct export *e = &exports[export_count];
        memcpy(e->mount, path, 8 + n + 1);
        links[LINKS + export_count].mount = e->mount;
        export_count++;
        vx_print("gate: exports %s, read-only", path + 8);
    }
}

void export_mend(struct ns *ns)
{
    for (unsigned i = 0; i < export_count; i++) {
        struct link *l = &links[LINKS + i];
        if (l->up && session_client_gone(&l->client))
            l->broken = true;
        if (l->up && l->broken) {
            // Only what was reading it ends.
            for (unsigned k = 0; k < SERVING; k++) {
                if (serving[k].conn && serving[k].link == l)
                    conn_abort(serving[k].conn);
            }
            link_drop(l);
        }
        if (!l->up)
            (void)link_attach(l, ns);
    }
}

// ---- the calls ----

static uint32_t node_new(void *ctx)
{
    return fid_new(((struct serving *)ctx)->link);
}

static void node_drop(void *ctx, uint32_t node)
{
    fid_clunk(((struct serving *)ctx)->link, node);
}

static struct ninep_qid qid_of(struct node_qid q)
{
    return (struct ninep_qid){q.kind == NODE_KIND_DIRECTORY ? NINEP_QTDIR : NINEP_QTFILE, q.version,
                              q.path};
}

static struct nx_entry entry_of(const struct node_stat *s)
{
    return (struct nx_entry){.name = {s->name.data, (uint16_t)s->name.count},
                             .qid = qid_of(s->qid),
                             .length = s->size,
                             .mtime = s->mtime > 0 ? (uint32_t)(s->mtime / 1000000000) : 0};
}

static void pump(struct serving *s);
static void answered(struct rpc *r, int32_t result, const struct node_batch_reply *reply);

static uint8_t out[NX_MSIZE];

// What nx said to do. The connection may be gone on return.
static void act(struct serving *s, enum nx_step step, size_t length, const struct nx_request *r)
{
    struct conn *c = s->conn;
    if (step == NX_REPLY) {
        if (conn_record(c, GW_DATA, out, length))
            conn_send(c);
        return;
    }
    if (step == NX_CLOSE) {
        conn_abort(c);
        return;
    }
    static char path[NX_DEPTH * 256];
    struct node_builder *b = rpc_build();
    switch (r->call) {
    case NX_WALK: {
        size_t n = 0;
        for (unsigned i = 0; i < r->nnames; i++) {
            if (i)
                path[n++] = '/';
            memcpy(path + n, r->names[i].s, r->names[i].n);
            n += r->names[i].n;
        }
        path[n] = '\0';
        node_build_walk(b, r->node, r->to, path);
        break;
    }
    case NX_STAT:
        node_build_stat(b, r->node, NODE_FIELDS_SIZE | NODE_FIELDS_MTIME);
        break;
    case NX_READ:
        // Without wait: a stream with nothing ends the read.
        node_build_read(b, r->node, r->offset, r->count, 0);
        break;
    case NX_READDIR:
        node_build_readdir(b, r->node, r->cursor, r->count,
                           NODE_FIELDS_NAME | NODE_FIELDS_SIZE | NODE_FIELDS_MTIME);
        break;
    }
    s->asked = r->call;
    if (!rpc_send(&s->rpc, (enum link_name)(s->link - links), gate_now() + CALL_WAIT, answered, s))
        conn_abort(c);
}

static void answered(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct serving *s = r->ctx;
    static struct nx_answer a;
    memset(&a, 0, sizeof a);
    static const uint64_t outcome[] = {[NX_WALK] = NODE_OUTCOME_WALK,
                                       [NX_STAT] = NODE_OUTCOME_STAT,
                                       [NX_READ] = NODE_OUTCOME_READ,
                                       [NX_READDIR] = NODE_OUTCOME_READDIR};
    a.error = !result && reply->results.data[0].tag != outcome[s->asked] ? NODE_ERROR_IO : result;
    if (!a.error) {
        switch (s->asked) {
        case NX_WALK: {
            const struct node_outcome_walk *w = reply->results.data[0].walk;
            if (w->qids.count)
                a.qid = qid_of(w->qids.data[w->qids.count - 1]);
            break;
        }
        case NX_STAT:
            a.entry = entry_of(&reply->results.data[0].stat->stat);
            break;
        case NX_READ:
            a.data = read_result(reply, 0, &a.length);
            break;
        case NX_READDIR: {
            const struct node_outcome_readdir *d = reply->results.data[0].readdir;
            for (uint32_t i = 0; i < d->entries.count && i < NX_ENTRIES; i++)
                a.entries[a.count++] = entry_of(&d->entries.data[i]);
            break;
        }
        }
    }
    size_t length = 0;
    struct nx_request next;
    struct conn *c = s->conn;
    act(s, nx_answer(&s->nx, &a, out, &length, &next), length, &next);
    if (s->conn == c) {
        pump(s);
        if (s->conn == c)
            conn_read_more(c);
    }
}

// Serves what has come, as far as it can without waiting.
static void pump(struct serving *s)
{
    struct conn *c = s->conn;
    while (s->conn == c && s->open && !s->rpc.busy && conn_room(c, REPLY_RECORD)) {
        int64_t n = ninep_frame(s->stream, s->have, NX_MSIZE);
        if (n < 0) {
            conn_abort(c);
            return;
        }
        if (!n)
            return;
        size_t length = 0;
        struct nx_request r;
        enum nx_step step = nx_message(&s->nx, s->stream, (size_t)n, out, &length, &r);
        s->have -= (size_t)n;
        memmove(s->stream, s->stream + n, s->have);
        act(s, step, length, &r);
    }
}

// ---- opening ----

static void opened(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    struct serving *s = r->ctx;
    struct conn *c = s->conn;
    // The union is read by its tag, which is the server's to get wrong.
    if (result || reply->results.data[2].tag != NODE_OUTCOME_STAT) {
        conn_answer(c, GP_FAILED, "the tree is not there now");
        return;
    }
    const struct nx_config config = {.node_new = node_new, .node_drop = node_drop, .ctx = s};
    nx_init(&s->nx, &config, s->root, qid_of(reply->results.data[2].stat->stat.qid));
    s->open = true;
    conn_answer(c, GP_OK, "");
    if (s->conn != c)
        return;
    pump(s);
    if (s->conn == c)
        conn_read_more(c);
}

void export_request(struct conn *c, const struct gw_request *r)
{
    struct link *l = nullptr;
    for (unsigned i = 0; i < export_count; i++) {
        if (!strcmp(exports[i].mount + 8, r->word[1]))
            l = &links[LINKS + i];
    }
    if (!l) {
        conn_answer(c, GP_BAD, "no such export");
        return;
    }
    if (!l->up) {
        conn_answer(c, GP_FAILED, "the tree is not there now");
        return;
    }
    struct serving *s = of(nullptr);
    if (!s) {
        conn_answer(c, GP_BUSY, "too many exports at once");
        return;
    }
    s->conn = c;
    s->link = l;
    s->open = false;
    s->have = 0;
    s->root = fid_new(l);
    s->nx = (struct nx){};
    conn_expect_data(c, s->record, sizeof s->record);
    struct node_builder *b = rpc_build();
    node_build_walk(b, 0, s->root, "");
    // The tree's server holds it to reading too.
    node_build_attenuate(b, s->root, NODE_RIGHTS_READ);
    node_build_stat(b, s->root, 0);
    if (!s->root ||
        !rpc_send(&s->rpc, (enum link_name)(l - links), gate_now() + CALL_WAIT, opened, s))
        conn_answer(c, GP_FAILED, "the tree is not there now");
}

// ---- for conn.c ----

bool export_data(struct conn *c, const uint8_t *data, size_t n)
{
    struct serving *s = of(c);
    if (!s)
        return false;
    if (n > sizeof s->stream - s->have) {
        conn_abort(c);
        return true;
    }
    memcpy(s->stream + s->have, data, n);
    s->have += n;
    pump(s);
    return true;
}

bool export_end(struct conn *c)
{
    if (!of(c))
        return false;
    conn_abort(c);
    return true;
}

bool export_may_read(const struct conn *c)
{
    const struct serving *s = of(c);
    return !s || s->have < NX_MSIZE;
}

void export_wrote(struct conn *c)
{
    struct serving *s = of(c);
    if (!s)
        return;
    pump(s);
    if (s->conn == c)
        conn_read_more(c);
}

void export_closed(struct conn *c)
{
    struct serving *s = of(c);
    if (!s)
        return;
    rpc_cancel(&s->rpc);
    if (s->open)
        nx_reset(&s->nx);
    fid_clunk(s->link, s->root);
    crypto_wipe(s->stream, sizeof s->stream);
    crypto_wipe(s->record, sizeof s->record);
    s->conn = nullptr;
    s->open = false;
}
