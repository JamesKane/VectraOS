// SPDX-License-Identifier: BSD-2-Clause
// Bulk rings (system §4.5): a client's ring mapped, its entries taken and run on
// the tree, its completions posted. The client is hostile: an entry is copied
// once and its slot freed before it runs, the rings' cursors are checked by the
// ring library, and what one ring may make the server hold is bounded by its own
// entry count.
#include "internal.h"

// Published completions make room for more entries to be taken; no more than
// this many times the ring's entries are taken before others get a turn.
#define BURST 2

struct nodeserve_ring {
    struct nodetree_bulk bulk; // first: the tree hands it back
    struct nodeserve *server;
    struct session *session;
    struct handle signal, bell;
    void *base;
    size_t mapped;
    struct ring sq, cq;
    uint32_t entries;
    uint32_t outstanding;                         // taken, its completion not yet published
    struct queue_cqe done[NODE_BULK_ENTRIES_MAX]; // waiting for room
    uint32_t first, count;
    int source;
    struct dispatch_timer more;
    // An entry run from pump can end this ring: a call that waited is tried
    // again after it, and clunks the fid. pump then frees it.
    bool pumping, ended;
};

static void ring_bell(struct nodeserve_ring *r, bool peer)
{
    if (peer)
        vx_doorbell_ring(r->bell);
}

static void flush(struct nodeserve_ring *r)
{
    while (r->count) {
        struct queue_cqe *slot = ring_produce(&r->cq);
        if (!slot)
            return;
        *slot = r->done[r->first];
        r->first = (r->first + 1) % NODE_BULK_ENTRIES_MAX;
        r->count--;
        r->outstanding--;
        bool peer = false;
        ring_publish(&r->cq, &peer);
        ring_bell(r, peer);
    }
}

static void pump(struct nodeserve_ring *r);
static void release_ring(struct nodeserve_ring *r);

static void again(struct dispatch_timer *t)
{
    pump((struct nodeserve_ring *)((char *)t - offsetof(struct nodeserve_ring, more)));
}

static void later(struct nodeserve_ring *r)
{
    dispatch_timer_arm(r->server->config.dispatcher, &r->more, 0, 0, again);
}

static void done(struct nodetree_bulk *k, uint64_t tag, int32_t status, uint32_t count)
{
    struct nodeserve_ring *r = (struct nodeserve_ring *)k;
    // Room: at most `outstanding` are here, and that is at most `entries`.
    r->done[(r->first + r->count) % NODE_BULK_ENTRIES_MAX] =
        (struct queue_cqe){.tag = tag, .status = status, .count = count};
    r->count++;
    flush(r);
    later(r); // there may be entries that waited for this room
}

static void pump(struct nodeserve_ring *r)
{
    ring_wait_end(&r->sq);
    ring_wait_end(&r->cq);
    flush(r);
    for (uint32_t taken = 0; r->outstanding < r->entries; taken++) {
        if (taken == BURST * r->entries) {
            later(r);
            return;
        }
        const struct node_sqe *slot = ring_consume(&r->sq);
        if (!slot)
            break;
        struct node_sqe e;
        memcpy(&e, slot, sizeof e);
        bool peer = false;
        ring_release(&r->sq, &peer);
        ring_bell(r, peer);
        r->outstanding++;
        r->pumping = true;
        nodetree_bulk_submit(r->session->ctx, &r->bulk, &e);
        r->pumping = false;
        if (r->ended) {
            release_ring(r);
            return;
        }
    }
    if (r->sq.broken || r->cq.broken) {
        nodetree_bulk_detach(r->session->ctx, &r->bulk); // r is gone
        return;
    }
    // Say it is about to wait, for the client to raise the Signal; if something
    // came meanwhile, go round again.
    if ((r->count && !ring_wait_begin(&r->cq)) ||
        (r->outstanding < r->entries && !ring_wait_begin(&r->sq)))
        later(r);
}

static void signalled(void *ctx, uint64_t bits)
{
    (void)bits;
    pump(ctx);
}

static void release_ring(struct nodeserve_ring *r)
{
    if (r->pumping) {
        r->ended = true;
        return;
    }
    struct nodeserve *n = r->server;
    if (r->source >= 0)
        dispatch_remove(n->config.dispatcher, r->source);
    dispatch_timer_cancel(n->config.dispatcher, &r->more);
    if (r->base)
        vx_unmap(n->config.self, (uintptr_t)r->base, r->mapped);
    if (r->signal.value)
        vx_close(&r->signal);
    if (r->bell.value)
        vx_close(&r->bell); // the client's gone bits
    for (uint32_t i = 0; i < NODESERVE_RINGS; i++) {
        if (n->ring[i] == r)
            n->ring[i] = nullptr;
    }
    vx_free(r);
}

static void gone(struct nodetree_bulk *k)
{
    release_ring((struct nodeserve_ring *)k);
}

// The Signal and the Doorbell the client handed over are what they should be.
static enum node_error check(const struct nodeserve_ring *r)
{
    struct vx_info_result signal, bell;
    if (vx_info(r->signal, &signal) != VX_OK || signal.kind != VX_KIND_SIGNAL ||
        !(signal.rights & VX_R_SIGNAL_WAIT) || vx_info(r->bell, &bell) != VX_OK ||
        bell.kind != VX_KIND_DOORBELL || !(bell.rights & VX_R_DOORBELL_RING))
        return NODE_ERROR_INVALID;
    return NODE_OK;
}

static enum node_error map(struct nodeserve_ring *r, struct handle memory,
                           const struct node_bulk_layout *l)
{
    struct vx_info_result info;
    size_t length = (l->size + VX_PAGE_SIZE - 1) / VX_PAGE_SIZE * VX_PAGE_SIZE;
    // Eager and of a fixed size: the server's touches cannot fault.
    if (vx_info(memory, &info) != VX_OK || info.kind != VX_KIND_MEMORY || info.b != VX_MEM_EAGER ||
        info.a < length / VX_PAGE_SIZE)
        return NODE_ERROR_INVALID;
    uint64_t at = 0;
    if (vx_map(r->server->config.self, memory, 0, length, 0, VX_MAP_READ | VX_MAP_WRITE, &at) !=
        VX_OK)
        return NODE_ERROR_INVALID;
    r->base = (void *)(uintptr_t)at;
    r->mapped = length;
    if (!ring_attach(&r->sq, r->base, ring_bytes(&l->sq), &l->sq, RING_CONSUMER) ||
        !ring_attach(&r->cq, (uint8_t *)r->base + l->cq_at, ring_bytes(&l->cq), &l->cq,
                     RING_PRODUCER))
        return NODE_ERROR_INVALID;
    r->bulk.data = (uint8_t *)r->base + l->data_at;
    return NODE_OK;
}

void nodeserve_attach_ring(struct nodeserve *n, struct session *s,
                           const struct node_attach_ring_request *request,
                           struct wire_handles *handles,
                           struct node_attach_ring_responder *responder)
{
    struct handle memory = wire_take(handles, request->memory);
    struct handle signal = wire_take(handles, request->signal);
    struct handle bell = wire_take(handles, request->doorbell);
    struct node_bulk_layout l;
    uint32_t slot = NODESERVE_RINGS, held = 0;
    for (uint32_t i = 0; i < NODESERVE_RINGS; i++) {
        if (!n->ring[i])
            slot = i < slot ? i : slot;
        else if (n->ring[i]->session == s)
            held++;
    }
    enum node_error e = NODE_OK;
    struct nodeserve_ring *r = nullptr;
    if (!node_bulk_layout(request->entries, request->data_size, &l))
        e = NODE_ERROR_INVALID;
    else if (slot == NODESERVE_RINGS || held == NODESERVE_RINGS_PER_SESSION)
        e = NODE_ERROR_NO_SPACE;
    else if ((!n->scratch && !(n->scratch = vx_alloc(NODE_BULK_IO))) || !(r = vx_alloc(sizeof *r)))
        e = NODE_ERROR_NO_SPACE;
    if (e) {
        if (signal.value)
            vx_close(&signal);
        if (bell.value)
            vx_close(&bell);
    } else {
        *r = (struct nodeserve_ring){
            .bulk = {.done = done,
                     .gone = gone,
                     .data_size = request->data_size,
                     .scratch = n->scratch},
            .server = n,
            .session = s,
            .signal = signal,
            .bell = bell,
            .entries = request->entries,
            .source = -1,
        };
        e = check(r);
        if (!e)
            e = map(r, memory, &l);
        if (!e) {
            r->source = dispatch_signal(n->config.dispatcher, r->signal, 1, signalled, r);
            if (r->source < 0)
                e = NODE_ERROR_NO_SPACE;
        }
        if (!e)
            e = nodetree_bulk_attach(s->ctx, request->fid, &r->bulk);
        if (e)
            release_ring(r);
        else
            n->ring[slot] = r;
    }
    if (memory.value)
        vx_close(&memory); // the mapping keeps it
    if (e) {
        node_attach_ring_fail(responder, e);
        return;
    }
    node_attach_ring_respond(responder);
    pump(r);
}
