// SPDX-License-Identifier: BSD-2-Clause
// The host's side of a port. The client is hostile: each submission is copied
// once and checked; the pieces a device is given are the host's own.
#include <port/kit.h>
#include <rt/string.h>

static const struct ring_shape sq_shape = {
    .slot_size = sizeof(struct port_sqe), .slot_count = PORT_DEPTH, .format = PORT_SQ_FORMAT};
static const struct ring_shape cq_shape = {
    .slot_size = sizeof(struct queue_cqe), .slot_count = PORT_DEPTH, .format = PORT_CQ_FORMAT};

static struct port_server *server_of(struct session *s)
{
    return s->server->config.ctx;
}

// Not the session's place: one that is draining keeps its client, and the
// session's place is used again.
static struct port_client *client_of(struct session *s)
{
    return s->ctx;
}

// Everything a client had, once nothing of it is with the device.
static void retire(struct port_server *s, struct port_client *c)
{
    if (c->session || c->flying)
        return;
    for (unsigned i = 0; i < PORT_BUFFERS; i++) {
        struct port_buffer *b = &c->buffer[i];
        if (b->memory.value)
            s->host->release(s->host->ctx, b->memory, b->segment, b->segments, b->pages, b->at);
    }
    if (c->mapped)
        (void)vx_unmap(s->self, (uint64_t)(uintptr_t)c->mapped, PORT_RING_BYTES);
    if (c->rings.value)
        vx_close(&c->rings);
    if (c->kick.value)
        vx_close(&c->kick);
    if (c->done.value)
        vx_close(&c->done);
    *c = (struct port_client){};
}

static void describe(void *ctx, struct port_describe_responder *responder)
{
    struct port_server *s = server_of(ctx);
    struct port_describe_reply reply = {};
    s->host->info(s->host->ctx, &reply.a, &reply.b, &reply.c);
    port_describe_respond(responder, &reply);
}

static void allocate(void *ctx, const struct port_allocate_request *request,
                     struct port_allocate_responder *responder)
{
    struct port_server *s = server_of(ctx);
    struct port_client *c = client_of(ctx);
    unsigned id = 0;
    while (id < PORT_BUFFERS && c->buffer[id].memory.value)
        id++;
    if (!request->pages || request->pages > PORT_PAGES) {
        port_allocate_fail(responder, PORT_ERROR_INVALID);
        return;
    }
    if (id == PORT_BUFFERS) {
        port_allocate_fail(responder, PORT_ERROR_BUDGET);
        return;
    }
    struct port_buffer *b = &c->buffer[id];
    int32_t error = s->host->allocate(s->host->ctx, request->pages, &b->memory, b->segment,
                                      &b->segments, &b->at);
    if (error) {
        *b = (struct port_buffer){};
        port_allocate_fail(responder, (enum port_error)error);
        return;
    }
    b->pages = request->pages;
    struct handle theirs = {};
    if (vx_duplicate(b->memory,
                     VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE,
                     &theirs) != VX_OK) {
        s->host->release(s->host->ctx, b->memory, b->segment, b->segments, b->pages, b->at);
        *b = (struct port_buffer){};
        port_allocate_fail(responder, PORT_ERROR_BUDGET);
        return;
    }
    struct wire_handles out = {};
    struct port_allocate_reply reply = {.memory = wire_put(&out, theirs), .id = id};
    port_allocate_respond(responder, &reply, &out);
}

static bool start_rings(struct port_server *s, struct port_client *c, struct handle *memory,
                        struct handle *kick)
{
    uint64_t at = 0;
    if (vx_mem_create(1, VX_MEM_EAGER, 0, &c->rings) != VX_OK ||
        vx_map(s->self, c->rings, 0, PORT_RING_BYTES, 0, VX_MAP_READ | VX_MAP_WRITE, &at) != VX_OK)
        return false;
    c->mapped = (uint8_t *)(uintptr_t)at;
    ring_create(c->mapped, &sq_shape);
    ring_create(c->mapped + PORT_CQ_AT, &cq_shape);
    if (!ring_attach(&c->sq, c->mapped, PORT_CQ_AT, &sq_shape, RING_CONSUMER) ||
        !ring_attach(&c->cq, c->mapped + PORT_CQ_AT, PORT_RING_BYTES - PORT_CQ_AT, &cq_shape,
                     RING_PRODUCER) ||
        vx_signal_create(&c->kick) != VX_OK)
        return false;
    // Asleep until the first kick: the client is told to raise it.
    (void)ring_wait_begin(&c->sq);
    if (vx_duplicate(c->rings,
                     VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE,
                     memory) != VX_OK)
        return false;
    if (vx_duplicate(c->kick, VX_R_GRANT | VX_R_INSPECT | VX_R_SIGNAL_RAISE, kick) == VX_OK)
        return true;
    vx_close(memory);
    return false;
}

// What a start that failed had made: the client may try again.
static void drop_rings(struct port_server *s, struct port_client *c)
{
    if (c->mapped)
        (void)vx_unmap(s->self, (uint64_t)(uintptr_t)c->mapped, PORT_RING_BYTES);
    c->mapped = nullptr;
    struct handle *const made[] = {&c->rings, &c->kick, &c->done};
    for (unsigned i = 0; i < 3; i++)
        if (made[i]->value)
            vx_close(made[i]);
}

static void start(void *ctx, const struct port_start_request *request, struct wire_handles *handles,
                  struct port_start_responder *responder)
{
    struct port_server *s = server_of(ctx);
    struct port_client *c = client_of(ctx);
    struct handle memory = {}, kick = {};
    if (c->started) {
        port_start_fail(responder, PORT_ERROR_INVALID);
        return;
    }
    c->done = wire_take(handles, request->done);
    if (!c->done.value || !start_rings(s, c, &memory, &kick)) {
        drop_rings(s, c);
        port_start_fail(responder, PORT_ERROR_BUDGET);
        return;
    }
    c->started = true;
    if (s->watch)
        s->watch(s->host->ctx, (unsigned)(c - s->client), c->kick);
    struct wire_handles out = {};
    struct port_start_reply reply = {.rings = wire_put(&out, memory), .kick = wire_put(&out, kick)};
    port_start_respond(responder, &reply, &out);
}

static const struct port_server_ops ops = {
    .describe = describe, .allocate = allocate, .start = start};

static enum session_refusal on_attach(void *ctx, struct session *session)
{
    struct port_server *s = ctx;
    for (unsigned i = 0; i < PORT_CLIENTS; i++) {
        if (s->client[i].open)
            continue;
        s->client[i] = (struct port_client){.session = session, .open = true};
        session->ctx = &s->client[i];
        return 0;
    }
    return SESSION_NO_ROOM;
}

static void on_end(void *ctx, struct session *session)
{
    struct port_server *s = ctx;
    struct port_client *c = session->ctx;
    if (!c || c->session != session)
        return;
    session->ctx = nullptr;
    c->session = nullptr;
    if (s->unwatch && c->started)
        s->unwatch(s->host->ctx, (unsigned)(c - s->client));
    if (s->host->cancel)
        s->host->cancel(s->host->ctx, (unsigned)(c - s->client));
    retire(s, c);
}

void port_server_init(struct port_server *s, struct handle self, struct handle endpoint,
                      const struct port_host_ops *host)
{
    *s = (struct port_server){.host = host, .self = self};
    session_server_init(&s->carriage,
                        &(struct session_server_config){.self = self,
                                                        .endpoint = endpoint,
                                                        .protocol = &port_protocol,
                                                        .ops = &ops,
                                                        .ctx = s,
                                                        .on_attach = on_attach,
                                                        .on_end = on_end,
                                                        .per_grant = 1},
                        s->session, PORT_CLIENTS);
}

// One completion out; the client is raised.
static void answer(struct port_client *c, uint64_t tag, int32_t status, uint32_t count)
{
    if (!c->session)
        return;
    struct queue_cqe *e = ring_produce(&c->cq);
    bool peer = false;
    // A client that does not take its completions loses them: its own doing.
    if (e) {
        *e = (struct queue_cqe){tag, status, count};
        ring_publish(&c->cq, &peer);
    }
    (void)vx_signal_raise(c->done, PORT_DONE);
}

// The pieces of b that cover [offset, offset + length).
static unsigned cut(const struct port_buffer *b, uint64_t offset, uint32_t length,
                    struct vx_segment *out)
{
    unsigned n = 0;
    uint64_t at = 0;
    for (unsigned i = 0; i < b->segments && length; i++) {
        uint64_t end = at + b->segment[i].length;
        if (offset < end) {
            uint64_t skip = offset - at, take = end - offset < length ? end - offset : length;
            out[n++] = (struct vx_segment){b->segment[i].address + skip, take};
            offset += take;
            length -= (uint32_t)take;
        }
        at = end;
    }
    return length ? 0 : n;
}

void port_poll(struct port_server *s, unsigned client)
{
    struct port_client *c = &s->client[client];
    if (client >= PORT_CLIENTS || !c->session || !c->started)
        return;
    uint64_t bits;
    (void)vx_signal_wait(c->kick, PORT_DONE, 1, 0, &bits);
    ring_wait_end(&c->sq);
    // At most a ring's worth a call, and one more look after going to sleep.
    for (unsigned turn = 0; turn < 2 * PORT_DEPTH && c->session; turn++) {
        if (c->flying == PORT_DEPTH)
            return; // a completion brings us back
        const struct port_sqe *slot = ring_consume(&c->sq);
        if (!slot) {
            if (ring_wait_begin(&c->sq) || c->sq.broken)
                return;
            ring_wait_end(&c->sq);
            continue;
        }
        struct port_sqe e = *slot;
        bool peer = false;
        ring_release(&c->sq, &peer);
        struct port_io *io = c->io;
        while (io->used)
            io++;
        *io = (struct port_io){.op = e.head.op,
                               .offset = e.offset,
                               .length = e.length,
                               .tag = e.head.tag,
                               .client = client,
                               .used = true};
        if (e.length) {
            const struct port_buffer *b =
                e.buffer < PORT_BUFFERS && c->buffer[e.buffer].memory.value ? &c->buffer[e.buffer]
                                                                            : nullptr;
            if (b && (uint64_t)e.buffer_offset + e.length <= (uint64_t)b->pages * VX_PAGE_SIZE)
                io->segments = cut(b, e.buffer_offset, e.length, io->segment);
            if (io->segments && b->at)
                io->at = b->at + e.buffer_offset;
            if (!io->segments) {
                io->used = false;
                answer(c, e.head.tag, PORT_ERROR_INVALID, 0);
                continue;
            }
        }
        c->flying++;
        s->host->issue(s->host->ctx, io);
    }
    // The client keeps them coming: go round again rather than sleep on them.
    (void)vx_signal_raise(c->kick, PORT_DONE);
}

void port_complete(struct port_server *s, struct port_io *io, int32_t status, uint32_t count)
{
    if (!io->used || io->client >= PORT_CLIENTS)
        return;
    struct port_client *c = &s->client[io->client];
    bool full = c->flying == PORT_DEPTH;
    io->used = false;
    c->flying--;
    answer(c, io->tag, status, count);
    if (!c->session)
        retire(s, c);
    else if (full)
        (void)vx_signal_raise(c->kick, PORT_DONE);
}
