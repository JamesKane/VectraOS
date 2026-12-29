// SPDX-License-Identifier: BSD-2-Clause
// Sessions, fids and the one reconnection rule (system §5.1). A batch sent by
// path walks from the session's root, so it can be built again on a new session.
#include "internal.h"

#define ATTEMPTS 3

uint64_t ns_now(void)
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = support->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    ticks = (uint64_t)high << 32 | low;
#endif
    return ticks / hz * UINT64_C(1000000000) + ticks % hz * UINT64_C(1000000000) / hz;
}

uint64_t ns_deadline(const struct ns_hub *hub)
{
    return ns_now() + hub->timeout;
}

// ---- conns ----

struct conn *ns_conn_new(struct ns_hub *hub, struct handle service)
{
    unsigned i = 0;
    while (i < NS_CONNS_MAX && hub->conn[i])
        i++;
    struct conn *c = i < NS_CONNS_MAX ? vx_alloc(sizeof *c) : nullptr;
    if (!c) {
        vx_close(&service);
        return nullptr;
    }
    c->service = service;
    c->fids[0] = 1;
    c->reply = (struct wire_message){.data = c->reply_data, .capacity = sizeof c->reply_data};
    session_client_init(&c->client, &(struct session_client_config){.self = hub->self,
                                                                    .service = service,
                                                                    .protocol = &node_protocol});
    hub->conn[i] = c;
    return c;
}

static uint64_t cookie_of(const struct ns_hub *hub, const struct conn *c)
{
    uint64_t i = 0;
    while (hub->conn[i] != c)
        i++;
    return i + 1;
}

void ns_conn_reset(struct ns_hub *hub, struct conn *c)
{
    if (c->watched)
        vx_waitset_watch(hub->set, (struct handle){}, 0, cookie_of(hub, c), 0);
    c->watched = false;
    session_client_close(&c->client);
    c->instance++;
    memset(c->fids, 0, sizeof c->fids);
    c->fids[0] = 1;
    for (unsigned i = 0; i < NS_WATCHES_MAX; i++) {
        if (hub->watch[i].conn == c && !hub->watch[i].over)
            hub->watch[i].lost = true;
    }
}

void ns_conn_put(struct ns_hub *hub, struct conn *c)
{
    if (--c->refs)
        return;
    ns_conn_reset(hub, c);
    vx_close(&c->service);
    for (unsigned i = 0; i < NS_CONNS_MAX; i++) {
        if (hub->conn[i] == c)
            hub->conn[i] = nullptr;
    }
    vx_free(c);
}

void ns_hub_put(struct ns_hub *hub)
{
    if (--hub->refs)
        return;
    vx_close(&hub->set);
    vx_free(hub);
}

enum vx_status ns_conn_ready(struct ns_hub *hub, struct conn *c)
{
    if (c->client.session.value && session_client_gone(&c->client))
        ns_conn_reset(hub, c);
    if (c->client.session.value)
        return VX_OK;
    enum vx_status status = session_client_attach(&c->client, ns_deadline(hub));
    if (status != VX_OK)
        return status;
    status = vx_waitset_watch(hub->set, c->client.signal, SESSION_RING | SESSION_GONE,
                              cookie_of(hub, c), 0);
    c->watched = status == VX_OK;
    return status;
}

// A call failed with *result, a status negated. REVOKED: it never ran, and the
// session is no more. CANCELED: the server dropped it, or died with it, so it
// may have run. Sent again, only what has no side effect.
bool ns_retry(struct ns_hub *hub, struct conn *c, int32_t *result, bool safe, unsigned attempt)
{
    bool never_ran = *result == -(int32_t)VX_REVOKED;
    bool dropped = *result == -(int32_t)VX_CANCELED;
    if (!never_ran && !dropped)
        return false;
    if (never_ran || session_client_gone(&c->client))
        ns_conn_reset(hub, c);
    if (!never_ran && !safe) {
        *result = NODE_ERROR_STALE;
        return false;
    }
    return attempt + 1 < ATTEMPTS;
}

// ---- fids ----

uint32_t ns_fid_new(struct conn *c)
{
    for (uint32_t i = 0; i < NS_FIDS / 64; i++) {
        if (c->fids[i] == UINT64_MAX)
            continue;
        uint32_t bit = (uint32_t)__builtin_ctzll(~c->fids[i]);
        c->fids[i] |= UINT64_C(1) << bit;
        return i * 64 + bit;
    }
    return 0;
}

void ns_fid_free(struct conn *c, uint32_t fid)
{
    if (fid)
        c->fids[fid / 64] &= ~(UINT64_C(1) << fid % 64);
}

void ns_clunk(struct ns_hub *hub, struct conn *c, uint32_t fid, uint32_t instance)
{
    if (!fid || c->instance != instance)
        return;
    if (c->client.session.value) {
        node_build(&c->batch);
        node_build_clunk(&c->batch, fid);
        const struct node_batch_reply *reply;
        int32_t result = ns_send(hub, c, &reply, ns_deadline(hub));
        if (result == -(int32_t)VX_REVOKED)
            ns_conn_reset(hub, c);
    }
    if (c->instance == instance)
        ns_fid_free(c, fid);
}

// ---- batches ----

uint32_t ns_build_walk(struct node_builder *b, uint32_t to, const char *path)
{
    uint32_t ops = 0, from = 0;
    do {
        unsigned names = 0;
        const char *p = path;
        while (*p && names < WALK_NAMES) {
            if (*p == '/')
                names++;
            p++;
        }
        if (p == path) {
            node_build_walk(b, from, to, "");
        } else {
            // The builder keeps names by where they are, and node_build_walk
            // takes one string: the names of this stretch are put in here.
            uint32_t first = b->names, count = 0;
            const char *at = path;
            while (at < p) {
                size_t length = 0;
                while (at + length < p && at[length] != '/')
                    length++;
                if (b->names == NODE_BUILDER_NAMES || b->count == NODE_MAX_OPS) {
                    b->full = true;
                    return 0;
                }
                b->name[b->names++] = (struct wire_string){length, at};
                count++;
                at += length + (at[length] == '/');
            }
            if (b->count == NODE_MAX_OPS) {
                b->full = true;
                return 0;
            }
            union node_op_args *a = &b->arg[b->count];
            a->walk = (struct node_op_walk){from, to, {count, b->name + first}};
            b->op[b->count++] = (struct node_op){.tag = NODE_OP_WALK, .body = a};
        }
        from = to;
        path = p;
        ops++;
    } while (*path);
    return ops;
}

int32_t ns_send(struct ns_hub *hub, struct conn *c, const struct node_batch_reply **reply,
                uint64_t deadline)
{
    (void)hub;
    wire_message_release(&c->reply);
    return node_build_call(&c->batch, &c->client.wire, &c->reply, reply, deadline);
}
