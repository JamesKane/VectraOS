// SPDX-License-Identifier: BSD-2-Clause
#include <port/kit.h>
#include <rt/string.h>

static const struct ring_shape sq_shape = {
    .slot_size = sizeof(struct port_sqe), .slot_count = PORT_DEPTH, .format = PORT_SQ_FORMAT};
static const struct ring_shape cq_shape = {
    .slot_size = sizeof(struct queue_cqe), .slot_count = PORT_DEPTH, .format = PORT_CQ_FORMAT};

static int32_t start(struct port *p)
{
    struct handle theirs = {};
    if (vx_duplicate(p->done, VX_R_GRANT | VX_R_INSPECT | VX_R_SIGNAL_RAISE, &theirs) != VX_OK)
        return -(int32_t)VX_NO_MEMORY;
    struct wire_handles send = {};
    struct wire_message reply = {.data = p->session.tx, .capacity = sizeof p->session.tx};
    const struct port_start_reply *out;
    struct port_start_request request = {.done = wire_put(&send, theirs)};
    int32_t result = port_start(&p->session.wire, &request, &send, &reply, &out, 0);
    if (result)
        return result;
    p->rings = wire_take(&reply.handles, out->rings);
    p->kick = wire_take(&reply.handles, out->kick);
    wire_message_release(&reply);
    uint64_t at = 0;
    if (!p->kick.value ||
        vx_map(p->self, p->rings, 0, PORT_RING_BYTES, 0, VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK)
        return -(int32_t)VX_NO_MEMORY;
    p->mapped = (uint8_t *)(uintptr_t)at;
    if (!ring_attach(&p->sq, p->mapped, PORT_CQ_AT, &sq_shape, RING_PRODUCER) ||
        !ring_attach(&p->cq, p->mapped + PORT_CQ_AT, PORT_RING_BYTES - PORT_CQ_AT, &cq_shape,
                     RING_CONSUMER))
        return -(int32_t)VX_UNSUPPORTED;
    return 0;
}

int32_t port_open(struct port *p, struct handle self, struct handle service)
{
    memset(p, 0, sizeof *p);
    p->self = self;
    if (vx_signal_create(&p->done) != VX_OK)
        return -(int32_t)VX_NO_MEMORY;
    // The session rings the same Signal, so that one wait sees the host end.
    session_client_init(&p->session, &(struct session_client_config){.self = self,
                                                                     .service = service,
                                                                     .protocol = &port_protocol,
                                                                     .signal = p->done,
                                                                     .ring_bits = PORT_RING,
                                                                     .gone_bits = PORT_GONE});
    int32_t result = start(p);
    if (result)
        port_close(p);
    return result;
}

void port_close(struct port *p)
{
    session_client_close(&p->session);
    for (unsigned i = 0; i < p->buffers; i++) {
        (void)vx_unmap(p->self, (uint64_t)(uintptr_t)p->buffer[i].at, p->buffer[i].bytes);
        vx_close(&p->buffer[i].memory);
    }
    if (p->mapped)
        (void)vx_unmap(p->self, (uint64_t)(uintptr_t)p->mapped, PORT_RING_BYTES);
    if (p->rings.value)
        vx_close(&p->rings);
    if (p->kick.value)
        vx_close(&p->kick);
    if (p->done.value)
        vx_close(&p->done);
    p->mapped = nullptr;
    p->buffers = 0;
    p->outstanding = 0;
    memset(p->owed, 0, sizeof p->owed);
}

int32_t port_info(struct port *p, uint64_t *a, uint64_t *b, uint64_t *c)
{
    uint8_t data[64] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    const struct port_describe_reply *out;
    int32_t result = port_describe(&p->session.wire, &reply, &out, 0);
    if (!result) {
        *a = out->a;
        *b = out->b;
        *c = out->c;
    }
    wire_message_release(&reply);
    return result;
}

int32_t port_buffer(struct port *p, uint32_t pages, unsigned *number, uint8_t **at)
{
    if (p->buffers == PORT_BUFFERS)
        return PORT_ERROR_BUDGET;
    uint8_t data[64] __attribute__((aligned(8)));
    struct wire_message reply = {.data = data, .capacity = sizeof data};
    const struct port_allocate_reply *out;
    int32_t result = port_allocate(
        &p->session.wire, &(struct port_allocate_request){.pages = pages}, &reply, &out, 0);
    if (result)
        return result;
    struct handle memory = wire_take(&reply.handles, out->memory);
    uint32_t id = out->id;
    wire_message_release(&reply);
    uint64_t address = 0, bytes = (uint64_t)pages * VX_PAGE_SIZE;
    if (vx_map(p->self, memory, 0, bytes, 0, VX_MAP_READ | VX_MAP_WRITE, &address) != VX_OK) {
        vx_close(&memory);
        return -(int32_t)VX_NO_MEMORY;
    }
    unsigned n = p->buffers++;
    p->buffer[n].memory = memory;
    p->buffer[n].at = (uint8_t *)(uintptr_t)address;
    p->buffer[n].bytes = (uint32_t)bytes;
    p->id[n] = id;
    *number = n;
    *at = p->buffer[n].at;
    return 0;
}

bool port_submit(struct port *p, uint32_t op, uint64_t offset, unsigned number,
                 uint32_t buffer_offset, uint32_t length, uint64_t tag)
{
    if (!p->mapped || p->gone || p->outstanding == PORT_DEPTH || (length && number >= p->buffers))
        return false;
    struct port_sqe *e = ring_produce(&p->sq);
    if (!e)
        return false;
    *e = (struct port_sqe){.head = {.op = op, .tag = tag},
                           .offset = offset,
                           .buffer = length ? p->id[number] : 0,
                           .buffer_offset = buffer_offset,
                           .length = length};
    bool peer = false;
    ring_publish(&p->sq, &peer);
    p->outstanding++;
    unsigned n = 0;
    while (p->owed[n].owed)
        n++;
    p->owed[n].tag = tag;
    p->owed[n].owed = true;
    if (peer)
        (void)vx_signal_raise(p->kick, PORT_DONE);
    return true;
}

// True if a completion was owed under tag, which now is not.
static bool settle(struct port *p, uint64_t tag)
{
    for (unsigned i = 0; i < PORT_DEPTH; i++) {
        if (p->owed[i].owed && p->owed[i].tag == tag) {
            p->owed[i].owed = false;
            p->outstanding--;
            return true;
        }
    }
    return false;
}

static bool take(struct port *p, struct queue_cqe *out)
{
    const struct queue_cqe *e;
    // What the host says of a submission it does not owe is dropped.
    for (unsigned turn = 0; turn < PORT_DEPTH && (e = ring_consume(&p->cq)); turn++) {
        *out = *e;
        bool peer = false;
        ring_release(&p->cq, &peer);
        if (settle(p, out->tag))
            return true;
    }
    return false;
}

bool port_reap(struct port *p, struct queue_cqe *out)
{
    if (!p->mapped)
        return false;
    if (take(p, out))
        return true;
    if (!p->gone && !session_client_gone(&p->session))
        return false;
    p->gone = true;
    // What it answered before it ended, then the rest.
    if (take(p, out))
        return true;
    for (unsigned i = 0; i < PORT_DEPTH; i++) {
        if (p->owed[i].owed) {
            *out = (struct queue_cqe){p->owed[i].tag, PORT_ERROR_GONE, 0};
            return settle(p, out->tag);
        }
    }
    return false;
}

bool port_wait(struct port *p, struct queue_cqe *out, uint64_t deadline)
{
    for (;;) {
        uint64_t bits;
        if (port_reap(p, out))
            return true;
        // A wait takes the bits it finds: an end seen here is kept.
        if (vx_signal_wait(p->done, PORT_DONE | PORT_GONE, deadline, 0, &bits) != VX_OK)
            return port_reap(p, out);
        if (bits & PORT_GONE)
            p->gone = true;
    }
}
