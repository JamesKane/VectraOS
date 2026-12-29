// SPDX-License-Identifier: BSD-2-Clause
// The client's end of a bulk ring (system §4.5). It makes the memory and both
// rings, hands the server a Signal to wait on and a Doorbell to ring, and takes
// nothing the server writes on trust.
#include "internal.h"
#include <node/bulk.h>

enum { BELL_RING = 1, BELL_GONE = 2 };

struct ns_bulk {
    struct ns_file *file;
    struct handle memory, up, down, ring; // up: raised for the server; down: rung by it
    uint8_t *base;
    size_t mapped;
    struct node_bulk_layout layout;
    struct ring sq, cq;
    bool over;
    uint32_t outstanding;
    // The writes in flight, by tag, for close.
    uint32_t writes;
    uint64_t write[NODE_BULK_ENTRIES_MAX];
};

static void raise(struct ns_bulk *b, bool peer)
{
    if (peer)
        vx_signal_raise(b->up, 1);
}

static void destroy(struct ns_bulk *b)
{
    b->file->hub->rings--;
    if (b->base)
        vx_unmap(b->file->hub->self, (uintptr_t)b->base, b->mapped);
    if (b->memory.value)
        vx_close(&b->memory);
    if (b->up.value)
        vx_close(&b->up);
    if (b->down.value)
        vx_close(&b->down);
    ns_close(b->file); // the clunk ends the server's side
    vx_free(b);
}

static enum vx_status prepare(struct ns_bulk *b)
{
    uint64_t at = 0;
    b->mapped = (b->layout.size + VX_PAGE_SIZE - 1) / VX_PAGE_SIZE * VX_PAGE_SIZE;
    // Eager and of a fixed size: the server's touches cannot fault.
    enum vx_status status = vx_mem_create(b->mapped / VX_PAGE_SIZE, VX_MEM_EAGER, 0, &b->memory);
    if (status == VX_OK)
        status =
            vx_map(b->file->hub->self, b->memory, 0, b->mapped, 0, VX_MAP_READ | VX_MAP_WRITE, &at);
    if (status != VX_OK)
        return status;
    b->base = (uint8_t *)(uintptr_t)at;
    ring_create(b->base, &b->layout.sq);
    ring_create(b->base + b->layout.cq_at, &b->layout.cq);
    if (!ring_attach(&b->sq, b->base, ring_bytes(&b->layout.sq), &b->layout.sq, RING_PRODUCER) ||
        !ring_attach(&b->cq, b->base + b->layout.cq_at, ring_bytes(&b->layout.cq), &b->layout.cq,
                     RING_CONSUMER))
        return VX_INVALID;
    status = vx_signal_create(&b->up);
    if (status == VX_OK)
        status = vx_signal_create(&b->down);
    return status;
}

// Sends the three handles; the server's are what it needs and no more.
static int32_t attach(struct ns_bulk *b, uint64_t data_size)
{
    struct handle memory = {}, signal = {}, bell = {};
    enum vx_status status = vx_duplicate(
        b->memory, VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE,
        &memory);
    if (status == VX_OK)
        status = vx_duplicate(b->up, VX_R_GRANT | VX_R_INSPECT | VX_R_SIGNAL_WAIT, &signal);
    if (status == VX_OK)
        status = vx_doorbell_create(b->down, BELL_RING, BELL_GONE, &bell);
    struct wire_handles handles = {};
    if (status != VX_OK) {
        if (memory.value)
            vx_close(&memory);
        if (signal.value)
            vx_close(&signal);
        return -(int32_t)status;
    }
    struct conn *c = b->file->conn;
    const struct node_attach_ring_request request = {
        .fid = b->file->fid,
        .memory = wire_put(&handles, memory),
        .signal = wire_put(&handles, signal),
        .doorbell = wire_put(&handles, bell),
        .entries = b->layout.sq.slot_count,
        .data_size = data_size,
    };
    wire_message_release(&c->reply);
    int32_t result =
        node_attach_ring(&c->client.wire, &request, &handles, &c->reply, ns_deadline(b->file->hub));
    wire_handles_close(&handles);
    return result;
}

int32_t ns_bulk_open(struct ns_file *f, uint32_t entries, uint64_t data_size, struct ns_bulk **out)
{
    *out = nullptr;
    entries = entries ? entries : NODE_BULK_ENTRIES;
    data_size = data_size ? data_size : (uint64_t)entries * NODE_BULK_IO;
    struct node_bulk_layout layout;
    struct wire_client *client;
    uint32_t fid;
    int32_t result = ns_file_session(f, &client, &fid);
    if (!result && !node_bulk_layout(entries, data_size, &layout))
        result = NODE_ERROR_INVALID;
    struct ns_bulk *b = result ? nullptr : vx_alloc(sizeof *b);
    if (!b) {
        ns_close(f);
        return result ? result : NODE_ERROR_NO_SPACE;
    }
    *b = (struct ns_bulk){.file = f, .layout = layout};
    f->hub->rings++;
    enum vx_status status = prepare(b);
    result = status == VX_OK ? attach(b, data_size) : -(int32_t)status;
    if (result) {
        destroy(b);
        return result;
    }
    *out = b;
    return 0;
}

uint8_t *ns_bulk_data(struct ns_bulk *b, uint64_t *size)
{
    *size = b->layout.size - b->layout.data_at;
    return b->base + b->layout.data_at;
}

int32_t ns_bulk_submit(struct ns_bulk *b, uint32_t op, uint64_t tag, uint64_t offset, uint64_t data,
                       uint64_t length)
{
    if (b->over || b->sq.broken)
        return NODE_ERROR_STALE;
    if (b->outstanding == b->layout.sq.slot_count)
        return NODE_ERROR_WOULD_BLOCK;
    struct node_sqe *slot = ring_produce(&b->sq);
    if (!slot)
        return b->sq.broken ? NODE_ERROR_STALE : NODE_ERROR_WOULD_BLOCK;
    *slot = (struct node_sqe){
        .head = {.op = op, .tag = tag}, .offset = offset, .length = length, .data = data};
    bool peer = false;
    ring_publish(&b->sq, &peer);
    raise(b, peer);
    b->outstanding++;
    // A server that completes what was not asked cannot push this out of bounds.
    if (op == NODE_BULK_WRITE && b->writes < NODE_BULK_ENTRIES_MAX)
        b->write[b->writes++] = tag;
    return 0;
}

// *write: it is a write that was in flight.
static bool take(struct ns_bulk *b, struct ns_completion *out, bool *write)
{
    *write = false;
    const struct queue_cqe *slot = ring_consume(&b->cq);
    if (!slot)
        return false;
    struct queue_cqe c;
    memcpy(&c, slot, sizeof c);
    bool peer = false;
    ring_release(&b->cq, &peer);
    raise(b, peer);
    *out = (struct ns_completion){c.tag, c.status, c.count};
    if (b->outstanding)
        b->outstanding--;
    for (uint32_t i = 0; i < b->writes; i++) {
        if (b->write[i] == c.tag) {
            b->write[i] = b->write[--b->writes];
            *write = true;
            break;
        }
    }
    return true;
}

// deadline has passed: what a wait would answer of it. 0 is for ever.
static int32_t expired(uint64_t deadline)
{
    if (!deadline || ns_now() < deadline)
        return 0;
    return -(int32_t)(deadline == 1 ? VX_WOULD_BLOCK : VX_TIMED_OUT);
}

static int32_t next(struct ns_bulk *b, uint64_t deadline, struct ns_completion *out, bool *write)
{
    for (unsigned pass = 0;; pass++) {
        // What was completed before the server went is still here.
        if (take(b, out, write))
            return 0;
        if (b->over || b->cq.broken)
            return NODE_ERROR_STALE;
        if (!ring_wait_begin(&b->cq)) {
            // Something came: round again, but not for ever on a ring that says
            // so and gives nothing.
            if (pass && expired(deadline))
                return expired(deadline);
            continue;
        }
        uint64_t bits = 0;
        enum vx_status status = vx_signal_wait(b->down, BELL_RING | BELL_GONE, deadline, 0, &bits);
        ring_wait_end(&b->cq);
        if (status != VX_OK)
            return -(int32_t)status;
        if (bits & BELL_GONE)
            b->over = true;
    }
}

int32_t ns_bulk_next(struct ns_bulk *b, uint64_t deadline, struct ns_completion *out)
{
    bool write;
    return next(b, deadline, out, &write);
}

int32_t ns_bulk_close(struct ns_bulk *b)
{
    uint64_t deadline = ns_deadline(b->file->hub);
    int32_t result = 0;
    while (!result && b->writes) {
        struct ns_completion c;
        bool write;
        result = next(b, deadline, &c, &write);
        if (!result && write) // only a write's status matters here
            result = c.status;
        // A server that completes what was never asked, again and again.
        if (!result && b->writes)
            result = expired(deadline);
    }
    destroy(b);
    return result;
}
