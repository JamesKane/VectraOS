// SPDX-License-Identifier: BSD-2-Clause
// A NodeTree served over a carriage in memory, on the fake kernel: a call's
// bytes go through a slot, its handles and token through the fake's messages.
// The real carriage (system §3.3) is not this. A client is a badge; its cookie
// picks the session.
#pragma once
#include <stdlib.h>
#include <node/client.h>
#include <node/tree.h>
#include <rt/test.h>
#include <sysfake/fake.h>

#if __STDC_HOSTED__
#include <string.h>
#endif

enum { SLOTS = 96, SESSIONS = 16 };
enum { FOREVER = 0 }; // a deadline

struct slot {
    uint8_t request[WIRE_MAX] __attribute__((aligned(8)));
    uint8_t reply[WIRE_MAX] __attribute__((aligned(8)));
    bool busy; // until the client takes the reply
};

struct rig;

// A held call the carriage looks after, as lib/session does.
struct held {
    struct held *next;
    struct wire_responder responder;
    struct nodetree_batch *batch;
};

struct client {
    struct wire_client client;
    struct rig *rig;
    struct handle badge;
    struct nodetree_session *session;
    struct node_builder b;
    struct wire_message reply; // of the last call
    const struct node_batch_reply *got;
    unsigned events_pending;
    uint8_t tx[WIRE_MAX] __attribute__((aligned(8)));
    uint8_t rx[WIRE_MAX] __attribute__((aligned(8)));
};

struct heap {
    size_t live;
    size_t fail_in; // the allocation that fails, counting down; 0: none
    bool failed;
};

struct rig {
    struct wire_server server;
    struct handle endpoint;
    struct nodetree *tree;
    struct heap heap;
    struct client client[SESSIONS];
    unsigned clients;
    struct slot slot[SLOTS];
    uint8_t server_tx[WIRE_MAX] __attribute__((aligned(8)));
    bool holds; // the carriage keeps held calls
    struct held *held;
    // The minter.
    unsigned minted;
    char path[512];
    uint32_t rights;
    uint64_t from, ticket;
    enum vx_status mint_status; // what it answers
    int64_t time;
};

static struct rig rig;

static void *heap_alloc(void *ctx, size_t size)
{
    struct heap *h = ctx;
    if (h->fail_in && !--h->fail_in) {
        h->failed = true;
        return nullptr;
    }
    h->live++;
    return calloc(1, size);
}

static void heap_free(void *ctx, void *p)
{
    struct heap *h = ctx;
    h->live--;
    free(p);
}

static void rig_hold(void *ctx, void *record, struct wire_responder *r,
                     struct nodetree_batch *batch)
{
    (void)ctx;
    struct held *h = record;
    *h = (struct held){rig.held, wire_responder_keep(r), batch};
    rig.held = h;
}

static void unlink_held(struct held *h)
{
    struct held **at = &rig.held;
    while (*at != h)
        at = &(*at)->next;
    *at = h->next;
}

static struct wire_responder rig_unhold(void *ctx, void *record)
{
    (void)ctx;
    struct held *h = record;
    unlink_held(h);
    return wire_responder_keep(&h->responder);
}

static const struct nodetree_holder rig_holder = {sizeof(struct held), rig_hold, rig_unhold};

// CALL_GONE of a call the carriage holds: it drops it and tells the tree.
static bool gone_here(vx_handle token)
{
    for (struct held *h = rig.held; h; h = h->next) {
        if (h->responder.to.token.value != token)
            continue;
        unlink_held(h);
        wire_responder_drop(&h->responder);
        nodetree_held_gone(h->batch);
        return true;
    }
    return false;
}

static struct vx_msg to_words(unsigned slot, const struct wire_message *m)
{
    struct vx_msg msg = {
        .tag = m->size, .words = 1 + m->handles.count, .handles = m->handles.count, .word = {slot}};
    for (uint32_t i = 0; i < m->handles.count; i++)
        msg.word[1 + i] = m->handles.handle[i].value;
    return msg;
}

static void from_words(struct wire_message *m, const struct vx_msg *msg, const uint8_t *bytes)
{
    memcpy(m->data, bytes, msg->tag);
    m->size = msg->tag;
    m->handles.count = msg->handles;
    for (uint32_t i = 0; i < msg->handles; i++)
        m->handles.handle[i].value = msg->word[1 + i];
}

static unsigned take_slot(const struct wire_message *request)
{
    for (unsigned s = 0; s < SLOTS; s++) {
        if (!rig.slot[s].busy) {
            rig.slot[s].busy = true;
            memcpy(rig.slot[s].request, request->data, request->size);
            return s;
        }
    }
    CHECK(!"out of slots");
    return 0;
}

static enum vx_status rig_start(struct wire_client *c, struct wire_message *request,
                                uint64_t deadline, struct wire_call *call)
{
    struct client *me = (struct client *)c;
    unsigned s = take_slot(request);
    struct vx_msg msg = to_words(s, request);
    call->route[0] = s;
    return vx_call_start(me->badge, &msg, deadline, &call->pending);
}

static enum vx_status collect(const struct vx_msg *msg, struct wire_message *reply)
{
    CHECK(msg->tag <= reply->capacity);
    from_words(reply, msg, rig.slot[msg->word[0]].reply);
    rig.slot[msg->word[0]].busy = false;
    return VX_OK;
}

static enum vx_status rig_finish(struct wire_client *c, struct wire_call *call,
                                 struct wire_message *reply)
{
    (void)c;
    struct vx_msg msg;
    enum vx_status status = vx_call_result(call->pending, &msg);
    return status == VX_OK ? collect(&msg, reply) : status;
}

static enum vx_status rig_call(struct wire_client *c, struct wire_message *request,
                               uint64_t deadline, struct wire_message *reply)
{
    struct client *me = (struct client *)c;
    unsigned s = take_slot(request);
    struct vx_msg msg = to_words(s, request), answer;
    enum vx_status status = vx_ipc_call(me->badge, &msg, &answer, deadline, 0);
    return status == VX_OK ? collect(&answer, reply) : status;
}

static void rig_cancel(struct wire_client *c, struct wire_call *call)
{
    (void)c;
    rig.slot[call->route[0]].busy = false;
    vx_call_cancel(call->pending);
}

static enum vx_status rig_reply(struct wire_server *s, struct wire_return *to,
                                struct wire_message *reply)
{
    (void)s;
    memcpy(rig.slot[to->route[0]].reply, reply->data, reply->size);
    struct vx_msg msg = to_words((unsigned)to->route[0], reply);
    return vx_reply(&to->token, &msg);
}

// Takes what is waiting on the endpoint, as the dispatcher will.
static void serve(struct handle endpoint)
{
    for (;;) {
        VX_INCOMING(in);
        if (vx_recv(endpoint, &in, 1, 0) != VX_OK)
            return;
        if (in.flags & VX_RECEIVED_KERNEL) {
            if (in.msg.tag == VX_TAG_CALL_GONE)
                CHECK(rig.holds ? gone_here((vx_handle)in.msg.word[0])
                                : nodetree_call_gone(rig.tree, (vx_handle)in.msg.word[0]));
            continue;
        }
        static uint8_t private[WIRE_MAX] __attribute__((aligned(8)));
        struct wire_message m = {.data = private, .capacity = WIRE_MAX};
        from_words(&m, &in.msg, rig.slot[in.msg.word[0]].request);
        struct wire_return to = {.token = vx_token_keep(&in.token), .route = {in.msg.word[0]}};
        CHECK(node_dispatch(&nodetree_ops, rig.client[in.cookie].session, &rig.server, &to, &m) ==
              VX_OK);
        CHECK(!to.token.value);
    }
}

static void serve_call(void *ctx, struct handle endpoint)
{
    (void)ctx;
    serve(endpoint);
}

static void events_pending(void *ctx)
{
    ((struct client *)ctx)->events_pending++;
}

// A new client whose session is at root.
static struct client *attach(struct treenode *root, uint32_t rights, uint32_t reply_max)
{
    CHECK(rig.clients < SESSIONS);
    unsigned cookie = rig.clients++;
    struct client *c = &rig.client[cookie];
    static const struct wire_client_ops ops = {rig_start, rig_finish, rig_call, rig_cancel};
    memset(c, 0, offsetof(struct client, tx));
    c->client = (struct wire_client){.ops = &ops, .tx = c->tx, .tx_capacity = WIRE_MAX};
    c->rig = &rig;
    c->reply = (struct wire_message){.data = c->rx, .capacity = WIRE_MAX};
    CHECK(vx_badge_create(rig.endpoint, cookie, &c->badge) == VX_OK);
    c->session = nodetree_session_new(
        rig.tree, root,
        &(struct nodetree_session_config){.rights = rights,
                                          .grant = 100 + cookie,
                                          .reply_max = reply_max,
                                          .events_pending = events_pending,
                                          .holder = rig.holds ? &rig_holder : nullptr,
                                          .ctx = c});
    CHECK(c->session || rig.heap.failed);
    node_build(&c->b);
    return c;
}

// The launcher's part: a session at the path, and the badge for it.
static enum vx_status mint(void *ctx, uint64_t from, const char *path, uint32_t rights,
                           uint64_t ticket, struct handle *out)
{
    (void)ctx;
    rig.minted++;
    snprintf(rig.path, sizeof rig.path, "%s", path);
    rig.rights = rights;
    rig.from = from;
    rig.ticket = ticket;
    if (rig.mint_status != VX_OK)
        return rig.mint_status;
    struct client *c = attach(nodetree_at(rig.tree, path), rights, 0);
    if (!c->session)
        return VX_NO_MEMORY;
    return vx_duplicate(c->badge, VX_R_GRANT | VX_R_INSPECT | VX_R_BADGE_CALL, out);
}

// A fake handle stands in for Memory, which the fake kernel has none of.
static enum vx_status share(void *ctx, struct handle memory, bool executable, struct handle *out)
{
    (void)ctx;
    (void)executable;
    return vx_duplicate(memory, VX_R_GRANT | VX_R_INSPECT, out);
}

static int64_t now(void *ctx)
{
    (void)ctx;
    return rig.time;
}

static void rig_up(void)
{
    static const struct wire_server_ops ops = {rig_reply};
    vx_fake_reset();
    memset(&rig.heap, 0, sizeof rig.heap);
    rig.clients = rig.minted = 0;
    rig.held = nullptr;
    rig.mint_status = VX_OK;
    rig.time = 1000;
    for (unsigned s = 0; s < SLOTS; s++)
        rig.slot[s].busy = false;
    rig.server = (struct wire_server){.ops = &ops, .tx = rig.server_tx, .tx_capacity = WIRE_MAX};
    CHECK(vx_endpoint_create(&rig.endpoint) == VX_OK);
    vx_fake_serve(rig.endpoint, serve_call, nullptr);
    rig.tree = nodetree_new(&(struct nodetree_config){
        .heap = {heap_alloc, heap_free, &rig.heap},
        .minter = {mint, nullptr},
        .now = now,
        .share_memory = share,
    });
    CHECK(rig.tree);
}

// Frees the tree; nothing may be left of it.
static void rig_down(void)
{
    nodetree_free(rig.tree);
    CHECK(rig.heap.live == 0);
}

// Sends what was built. Returns the error that ended the batch, or 0; the
// results are in c->got.
static int32_t go(struct client *c)
{
    wire_message_release(&c->reply);
    int32_t status = node_build_call(&c->b, &c->client, &c->reply, &c->got, FOREVER);
    node_build(&c->b);
    if (status)
        return status < 0 ? status : -1000;
    return node_reply_error(c->got);
}

// The same, with the index of the failure and the count of results checked.
#define FAILS(c, code, at)                                                                         \
    do {                                                                                           \
        CHECK(go(c) == (int32_t)(code));                                                           \
        CHECK(c->got && c->got->failure && c->got->failure->index == (at) &&                       \
              c->got->results.count == (at));                                                      \
    } while (0)
#define OK(c) CHECK(go(c) == 0)

#define RESULT(c, i, field) (c->got->results.data[i].field)

// The bytes the i'th result, a read, gave.
static bool read_is(struct client *c, unsigned i, const char *want)
{
    const struct wire_bytes *d = &RESULT(c, i, read)->data;
    return d->count == strlen(want) && !memcmp(d->data, want, d->count);
}

static inline bool string_is(struct wire_string s, const char *want)
{
    return s.count == strlen(want) && !memcmp(s.data, want, s.count);
}

static struct treenode *dir(struct treenode *parent, const char *name)
{
    struct treenode *n = nodetree_add_dir(parent, name);
    CHECK(n);
    return n;
}

#define ALL 0x3fu
