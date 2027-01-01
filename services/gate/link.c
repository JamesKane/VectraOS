// SPDX-License-Identifier: BSD-2-Clause
// gate's sessions with the services it is wired to, and calls on them that do
// not wait (M05-1 §5). The namespace is used only to learn the badges: a
// session of gate's own is made on each, so that fids are gate's to number.
#include "gate.h"

#define HALF (512u * 1024) // room for every write and reply in flight
#define REPLY_ROOM 12288u  // of one call
#define BULK_ROOM 40960u   // of one of net's, which may carry a push
#define CLUNKS 4           // at once
#define CLUNK_QUEUE 384
#define EXPORT_HALF (128u * 1024)

struct link links[LINKS + EXPORTS] = {
    [LINK_NET] = {.mount = "/net"},     [LINK_FACTOTUM] = {.mount = "/svc/factotum"},
    [LINK_LOG] = {.mount = "/svc/log"}, [LINK_LAUNCHER] = {.mount = "/svc/launcher"},
    [LINK_NODE] = {.mount = "/node"},   [LINK_ESP] = {.mount = "/svc/esp"},
};

static struct node_builder builder;
// Replies are read here, one at a time; what is in it is wiped after.
static uint8_t reply_data[WIRE_MAX] __attribute__((aligned(8)));

bool link_attach(struct link *l, struct ns *ns)
{
    static struct ns_member member[16];
    uint32_t members = ns_members(ns, member, 16);
    for (uint32_t i = 0; i < members && i < 16; i++) {
        if (strcmp(member[i].path, l->mount) != 0)
            continue;
        if (vx_duplicate(member[i].service, VX_R_GRANT | VX_R_INSPECT | VX_R_BADGE_CALL,
                         &l->badge) != VX_OK)
            return false;
        session_client_init(&l->client, &(struct session_client_config){
                                            .self = vx_self(),
                                            .service = l->badge,
                                            .protocol = &node_protocol,
                                            .half = l < &links[LINKS] ? HALF : EXPORT_HALF});
        if (session_client_attach(&l->client, gate_now() + GC_SECOND) != VX_OK) {
            vx_close(&l->badge);
            return false;
        }
        l->client.reply_room = l == &links[LINK_NET] ? BULK_ROOM : REPLY_ROOM;
        memset(l->fids, 0, sizeof l->fids);
        l->fids[0] = 1;
        l->up = true;
        l->broken = false;
        return true;
    }
    return false;
}

static void clunks_cancel(const struct link *l);

void link_drop(struct link *l)
{
    if (!l->up)
        return;
    clunks_cancel(l); // no call may be in flight when the session is closed
    l->up = l->broken = false;
    l->instance++;
    session_client_close(&l->client);
    vx_close(&l->badge);
}

uint32_t fid_new(struct link *l)
{
    for (unsigned i = 0; i < 4; i++) {
        if (l->fids[i] == UINT64_MAX)
            continue;
        uint32_t bit = (uint32_t)__builtin_ctzll(~l->fids[i]);
        l->fids[i] |= UINT64_C(1) << bit;
        return i * 64 + bit;
    }
    return 0;
}

static void fid_free(struct link *l, uint32_t fid)
{
    l->fids[fid / 64] &= ~(UINT64_C(1) << fid % 64);
}

struct node_builder *rpc_build(void)
{
    node_build(&builder);
    return &builder;
}

static void ready(void *ctx, uint64_t bits);

static bool watch(struct rpc *r)
{
    r->source = dispatch_call(&gate.loop, r->call.pending, ready, r);
    return r->source >= 0;
}

bool rpc_send(struct rpc *r, enum link_name link, uint64_t deadline, rpc_done *done, void *ctx)
{
    struct link *l = &links[link];
    if (r->busy || !l->up || builder.full)
        return false;
    r->link = l;
    r->ops = builder.count;
    r->done = done;
    r->ctx = ctx;
    r->call = (struct wire_call){};
    if (node_build_start(&builder, &l->client.wire, deadline, &r->call)) {
        l->broken |= session_client_gone(&l->client);
        return false;
    }
    if (!watch(r)) {
        wire_call_cancel(&l->client.wire, &r->call);
        return false;
    }
    r->busy = true;
    return true;
}

void rpc_cancel(struct rpc *r)
{
    if (!r->busy)
        return;
    dispatch_remove(&gate.loop, r->source);
    wire_call_cancel(&r->link->client.wire, &r->call);
    r->busy = false;
}

static void ready(void *ctx, uint64_t bits)
{
    (void)bits;
    struct rpc *r = ctx;
    struct link *l = r->link;
    struct wire_message message = {.data = reply_data, .capacity = sizeof reply_data};
    const struct node_batch_reply *reply = nullptr;
    int32_t result = node_batch_finish(&l->client.wire, &r->call, &message, &reply);
    if (result == -(int32_t)VX_WOULD_BLOCK && watch(r))
        return;
    r->busy = false;
    if (!result)
        result = reply->failure                   ? (int32_t)reply->failure->code
                 : reply->results.count != r->ops ? NODE_ERROR_IO
                                                  : 0;
    if (result < 0)
        l->broken |= session_client_gone(&l->client);
    r->done(r, result, result ? nullptr : reply);
    wire_message_release(&message);
    crypto_wipe(reply_data, sizeof reply_data); // it may have held keys
    clunk_kick();
}

// ---- clunks ----

static struct {
    struct link *link;
    uint32_t instance, fid;
} queue[CLUNK_QUEUE];
static unsigned queued;

static struct clunk {
    struct rpc rpc;
    struct link *link;
    uint32_t instance, fid;
} clunks[CLUNKS];

static void clunks_cancel(const struct link *l)
{
    for (unsigned i = 0; i < CLUNKS; i++) {
        if (clunks[i].link == l)
            rpc_cancel(&clunks[i].rpc);
    }
}

static void clunked(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)result; // an unbound fid answers an error, and is as free
    (void)reply;
    struct clunk *c = r->ctx;
    if (c->instance == c->link->instance)
        fid_free(c->link, c->fid);
}

void clunk_kick(void)
{
    for (unsigned i = 0; i < CLUNKS && queued; i++) {
        struct clunk *c = &clunks[i];
        if (c->rpc.busy)
            continue;
        c->link = queue[0].link;
        c->instance = queue[0].instance;
        c->fid = queue[0].fid;
        memmove(queue, queue + 1, --queued * sizeof *queue);
        if (c->instance != c->link->instance)
            continue;
        node_build_clunk(rpc_build(), c->fid);
        if (!rpc_send(&c->rpc, (enum link_name)(c->link - links), gate_now() + CALL_WAIT, clunked,
                      c))
            fid_free(c->link, c->fid);
    }
}

void fid_clunk(struct link *l, uint32_t fid)
{
    if (!fid || !l->up)
        return;
    if (queued == CLUNK_QUEUE) { // not with the limits of §6
        l->broken = true;
        return;
    }
    queue[queued].link = l;
    queue[queued].instance = l->instance;
    queue[queued++].fid = fid;
    clunk_kick();
}
