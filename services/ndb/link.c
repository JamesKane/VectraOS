// SPDX-License-Identifier: BSD-2-Clause
// ndb's session with net. The namespace is used only to learn the badge: a
// session of ndb's own is made on it, so that the fids are ndb's to number, and
// its calls are started and finished by the dispatcher, as gate's are.
#include "ndb.h"

#define HALF (128u * 1024) // room for every write and reply in flight
#define REPLY_ROOM 12288u  // of one call
#define CLUNKS 4           // at once
#define CLUNK_QUEUE 64

static struct {
    struct session_client client;
    struct handle badge;
    bool up, broken;
    uint32_t instance; // goes up when the session is given up
    uint64_t fids[4];  // in use; fid 0 is the root
} net;

static struct node_builder builder;
static uint8_t reply_data[WIRE_MAX] __attribute__((aligned(8)));

bool link_up(void)
{
    return net.up;
}

bool link_broken(void)
{
    return net.up && net.broken;
}

bool link_attach(struct ns *ns)
{
    static struct ns_member member[16];
    uint32_t members = ns_members(ns, member, 16);
    for (uint32_t i = 0; i < members && i < 16; i++) {
        if (strcmp(member[i].path, "/net") != 0)
            continue;
        if (vx_duplicate(member[i].service, VX_R_GRANT | VX_R_INSPECT | VX_R_BADGE_CALL,
                         &net.badge) != VX_OK)
            return false;
        session_client_init(&net.client, &(struct session_client_config){.self = vx_self(),
                                                                         .service = net.badge,
                                                                         .protocol = &node_protocol,
                                                                         .half = HALF});
        if (session_client_attach(&net.client, ndb_now() + SECOND) != VX_OK) {
            vx_close(&net.badge);
            return false;
        }
        net.client.reply_room = REPLY_ROOM;
        memset(net.fids, 0, sizeof net.fids);
        net.fids[0] = 1;
        net.up = true;
        net.broken = false;
        return true;
    }
    return false;
}

uint32_t fid_new(void)
{
    for (unsigned i = 0; i < 4; i++) {
        if (net.fids[i] == UINT64_MAX)
            continue;
        uint32_t bit = (uint32_t)__builtin_ctzll(~net.fids[i]);
        net.fids[i] |= UINT64_C(1) << bit;
        return i * 64 + bit;
    }
    return 0;
}

static void fid_free(uint32_t fid)
{
    net.fids[fid / 64] &= ~(UINT64_C(1) << fid % 64);
}

struct node_builder *rpc_build(void)
{
    node_build(&builder);
    return &builder;
}

static void ready(void *ctx, uint64_t bits);
static void expired(struct dispatch_timer *t);

static bool watch(struct rpc *r)
{
    r->source = dispatch_call(&loop, r->call.pending, ready, r);
    return r->source >= 0;
}

bool rpc_send(struct rpc *r, uint64_t deadline, rpc_done *done, void *ctx)
{
    if (r->busy || !net.up || builder.full)
        return false;
    r->ops = builder.count;
    r->done = done;
    r->ctx = ctx;
    r->call = (struct wire_call){};
    if (node_build_start(&builder, &net.client.wire, deadline, &r->call)) {
        net.broken |= session_client_gone(&net.client);
        return false;
    }
    if (!watch(r)) {
        wire_call_cancel(&net.client.wire, &r->call);
        return false;
    }
    r->busy = true;
    if (deadline)
        dispatch_timer_arm(&loop, &r->timer, deadline, 0, expired);
    return true;
}

void rpc_cancel(struct rpc *r)
{
    if (!r->busy)
        return;
    dispatch_timer_cancel(&loop, &r->timer);
    dispatch_remove(&loop, r->source);
    wire_call_cancel(&net.client.wire, &r->call);
    r->busy = false;
}

static void expired(struct dispatch_timer *t)
{
    struct rpc *r = (struct rpc *)(void *)((char *)t - offsetof(struct rpc, timer));
    rpc_cancel(r);
    r->done(r, -(int32_t)VX_TIMED_OUT, nullptr);
}

static void kick(void);

static void ready(void *ctx, uint64_t bits)
{
    (void)bits;
    struct rpc *r = ctx;
    struct wire_message message = {.data = reply_data, .capacity = sizeof reply_data};
    const struct node_batch_reply *reply = nullptr;
    int32_t result = node_batch_finish(&net.client.wire, &r->call, &message, &reply);
    if (result == -(int32_t)VX_WOULD_BLOCK && watch(r))
        return;
    dispatch_timer_cancel(&loop, &r->timer);
    r->busy = false;
    if (!result)
        result = reply->failure                   ? (int32_t)reply->failure->code
                 : reply->results.count != r->ops ? NODE_ERROR_IO
                                                  : 0;
    if (result < 0)
        net.broken |= session_client_gone(&net.client);
    r->done(r, result, result ? nullptr : reply);
    wire_message_release(&message);
    kick();
}

// ---- clunks ----

static struct {
    uint32_t instance, fid;
} queue[CLUNK_QUEUE];
static unsigned queued;

static struct clunk {
    struct rpc rpc;
    uint32_t instance, fid;
} clunks[CLUNKS];

static void clunked(struct rpc *r, int32_t result, const struct node_batch_reply *reply)
{
    (void)result; // an unbound fid answers an error, and is as free
    (void)reply;
    struct clunk *c = r->ctx;
    if (c->instance == net.instance)
        fid_free(c->fid);
}

static void kick(void)
{
    for (unsigned i = 0; i < CLUNKS && queued; i++) {
        struct clunk *c = &clunks[i];
        if (c->rpc.busy)
            continue;
        c->instance = queue[0].instance;
        c->fid = queue[0].fid;
        memmove(queue, queue + 1, --queued * sizeof *queue);
        if (c->instance != net.instance)
            continue;
        node_build_clunk(rpc_build(), c->fid);
        if (!rpc_send(&c->rpc, ndb_now() + CALL_WAIT, clunked, c))
            fid_free(c->fid);
    }
}

void fid_clunk(uint32_t fid)
{
    if (!fid || !net.up)
        return;
    if (queued == CLUNK_QUEUE) { // more than the requests can leave
        net.broken = true;
        return;
    }
    queue[queued].instance = net.instance;
    queue[queued++].fid = fid;
    kick();
}

void link_drop(void)
{
    if (!net.up)
        return;
    for (unsigned i = 0; i < CLUNKS; i++)
        rpc_cancel(&clunks[i].rpc);
    queued = 0;
    net.up = net.broken = false;
    net.instance++;
    session_client_close(&net.client);
    vx_close(&net.badge);
}
