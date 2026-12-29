// SPDX-License-Identifier: BSD-2-Clause
// The client's end. Each call in flight owns a stretch of the request half (if
// its request does not fit the words) and one of the reply half (if its reply
// may not), until it is finished or cancelled. A server cannot write a
// cancelled call's reply over a later one's: it is told of the cancel before it
// can receive any later call (kernel §3.4).
#include "internal.h"

_Thread_local unsigned session_handler_depth;

static void may_wait(void)
{
#if VX_DEBUG
    if (session_handler_depth)
        panic("session: a handler made a call that waits");
#endif
}

static enum vx_status refusal(uint64_t reason)
{
    static const enum vx_status of[] = {
        [SESSION_MALFORMED] = VX_INVALID,     [SESSION_NO_SESSION] = VX_REVOKED,
        [SESSION_TOO_BIG] = VX_LIMIT,         [SESSION_HAS_SESSION] = VX_BUSY,
        [SESSION_SCHEMA] = VX_UNSUPPORTED,    [SESSION_NO_ROOM] = VX_NO_MEMORY,
        [SESSION_NOT_GRANTED] = VX_NO_RIGHTS,
    };
    return reason >= SESSION_MALFORMED && reason <= SESSION_NOT_GRANTED ? of[reason] : VX_INVALID;
}

// ---- attach ----

static void unmap(struct session_client *c)
{
    if (c->base)
        vx_unmap(c->config.self, (uintptr_t)c->base, SESSION_PAGES(c->half) * VX_PAGE_SIZE);
    c->base = nullptr;
    if (c->memory.value)
        vx_close(&c->memory);
    if (c->own_signal && c->signal.value)
        vx_close(&c->signal);
    c->signal.value = 0;
    c->own_signal = false;
}

void session_client_close(struct session_client *c)
{
    if (c->session.value)
        vx_close(&c->session);
    unmap(c);
    memset(c->flight, 0, sizeof c->flight);
    c->gone = false;
    c->epoch++;
}

static enum vx_status prepare(struct session_client *c, struct handle *bell)
{
    uint64_t pages = SESSION_PAGES(c->half), at = 0;
    // Eager and of a fixed size: the server's touches cannot fault.
    enum vx_status status = vx_mem_create(pages, VX_MEM_EAGER, 0, &c->memory);
    if (status != VX_OK)
        return status;
    status = vx_map(c->config.self, c->memory, 0, pages * VX_PAGE_SIZE, 0,
                    VX_MAP_READ | VX_MAP_WRITE, &at);
    if (status != VX_OK)
        return status;
    c->base = (uint8_t *)(uintptr_t)at;
    queue_create(c->base + 2 * (size_t)c->half);
    if (!queue_consumer_attach(&c->events, c->base + 2 * (size_t)c->half, QUEUE_AREA))
        return VX_INVALID;
    uint64_t ring_bits = c->config.ring_bits, gone_bits = c->config.gone_bits;
    c->signal = c->config.signal;
    c->own_signal = !c->signal.value;
    if (c->own_signal) {
        status = vx_signal_create(&c->signal);
        if (status != VX_OK)
            return status;
        ring_bits = SESSION_RING;
        gone_bits = SESSION_GONE;
    }
    return vx_doorbell_create(c->signal, ring_bits, gone_bits, bell);
}

enum vx_status session_client_attach(struct session_client *c, uint64_t deadline)
{
    if (c->session.value)
        return VX_OK;
    may_wait();
    c->half = c->config.half ? c->config.half : SESSION_HALF_DEFAULT;
    if (c->half % VX_PAGE_SIZE || c->half < SESSION_HALF_MIN || c->half > SESSION_HALF_MAX)
        return VX_INVALID;
    struct handle bell = {};
    enum vx_status status = prepare(c, &bell);
    struct vx_msg m = {.tag = session_tag(SESSION_ATTACH, 0), .words = 7, .handles = 2}, reply;
    if (status == VX_OK) {
        memcpy(m.word, c->config.protocol->schema_hash, 32);
        m.word[4] = c->half;
        m.word[5] = c->memory.value;
        m.word[6] = bell.value;
        status = vx_ipc_call(c->config.service, &m, &reply, deadline, 0);
    }
    // The server's copy is then the only one: dropping it is "gone".
    if (bell.value)
        vx_close(&bell);
    if (status == VX_OK) {
        struct wire_handles got = {};
        session_take_handles(&got, &reply);
        if ((uint32_t)reply.tag == SESSION_ATTACHED && got.count == 1) {
            c->session = got.handle[0];
            got.count = 0;
        } else {
            status = (uint32_t)reply.tag == SESSION_REFUSED && reply.words >= 1
                         ? refusal(reply.word[0])
                         : VX_INVALID;
        }
        wire_handles_close(&got);
    }
    if (status != VX_OK)
        unmap(c);
    return status;
}

// ---- room in the halves ----

// The first stretch of at least `size` bytes that no call in flight owns, or,
// with largest set, the biggest one up to `size`. Its size is 0 if none.
static struct session_extent room(const struct session_client *c, bool reply, uint32_t size,
                                  bool largest)
{
    struct session_extent best = {};
    uint32_t at = 0;
    while (at < c->half) {
        // Where the next owned stretch at or after `at` begins and ends.
        uint32_t next = c->half, end = c->half;
        for (unsigned i = 0; i < SESSION_CALLS; i++) {
            const struct session_flight *f = &c->flight[i];
            const struct session_extent *e = reply ? &f->reply : &f->request;
            if (f->used && e->size && e->offset + e->size > at && e->offset < next) {
                next = e->offset;
                end = e->offset + e->size;
            }
        }
        uint32_t gap = next > at ? next - at : 0;
        if (gap >= size)
            return (struct session_extent){at, size};
        if (largest && gap > best.size)
            best = (struct session_extent){at, gap};
        at = end;
    }
    return best;
}

// The size of a reply of this type if it can only be one size, else 0.
static size_t fixed_size(const struct wire_type *t)
{
    if (!t)
        return WIRE_HEADER;
    for (uint32_t i = 0; t->cls == WIRE_T_STRUCT && i < t->count; i++) {
        switch (t->fields[i].type->cls) {
        case WIRE_T_INT:
        case WIRE_T_BOOL:
        case WIRE_T_ENUM:
        case WIRE_T_BITS:
        case WIRE_T_HANDLE:
            break;
        default:
            return 0;
        }
    }
    return t->cls == WIRE_T_STRUCT ? WIRE_HEADER + ((t->size + 7u) & ~7u) : 0;
}

static const struct wire_method *method_of(const struct session_client *c,
                                           const struct wire_message *request)
{
    struct wire_header header;
    memcpy(&header, request->data, sizeof header);
    const struct wire_protocol *p = c->config.protocol;
    for (uint32_t i = 0; i < p->method_count; i++) {
        if (p->methods[i].ordinal == header.ordinal)
            return &p->methods[i];
    }
    return nullptr;
}

// Claims a flight and its room, and writes the request into *m.
static enum vx_status compose(struct session_client *c, const struct wire_message *request,
                              bool started, struct vx_msg *m, unsigned *index)
{
    unsigned i = 0;
    while (i < SESSION_CALLS && c->flight[i].used)
        i++;
    const struct wire_method *method = method_of(c, request);
    if (i == SESSION_CALLS)
        return VX_LIMIT;
    if (!method)
        return VX_INVALID;
    struct session_flight f = {.used = true};
    // A reply of one size that always fits the words needs no room; nor do
    // errors, which are smaller still.
    size_t fixed = fixed_size(method->reply);
    if (!method->one_way && (!fixed || fixed > (VX_MSG_WORDS - WIRE_HANDLES) * 8)) {
        uint32_t want = started ? c->reply_room : WIRE_MAX;
        want = want < c->half ? want : c->half;
        f.reply = room(c, true, want, !started);
        if (!f.reply.size)
            return VX_LIMIT;
    }
    uint32_t handles = request->handles.count;
    bool inline_fits = request->size <= (VX_MSG_WORDS - 1 - handles) * 8;
    if (!inline_fits) {
        f.request = room(c, false, (uint32_t)request->size, false);
        if (!f.request.size)
            return VX_LIMIT;
        session_copy_in(c->base + f.request.offset, request->data, request->size);
    }
    *m = (struct vx_msg){.words = 1, .word = {(uint64_t)f.reply.offset << 32 | f.reply.size}};
    if (inline_fits) {
        m->tag = session_tag(SESSION_INLINE, request->size);
        memcpy(&m->word[1], request->data, request->size);
        m->words += (uint32_t)(request->size / 8);
    } else {
        m->tag = session_tag(SESSION_HALF, 0);
        m->word[m->words++] = (uint64_t)f.request.offset << 32 | request->size;
    }
    session_put_handles(m, &request->handles);
    c->flight[i] = f;
    *index = i;
    return VX_OK;
}

// Takes the reply apart into `out`, which has no handles yet.
static enum vx_status parse(struct session_client *c, const struct session_flight *f,
                            const struct vx_msg *m, struct wire_message *out)
{
    struct wire_handles got = {};
    session_take_handles(&got, m);
    enum vx_status status = VX_INVALID;
    uint32_t words = m->words - got.count;
    size_t length = m->tag >> 32;
    switch ((uint32_t)m->tag) {
    case SESSION_REPLY_INLINE:
        if (length > (size_t)words * 8 || length % 8)
            break;
        if (length > out->capacity) {
            status = VX_LIMIT;
            break;
        }
        memcpy(out->data, m->word, length);
        status = VX_OK;
        break;
    case SESSION_REPLY_HALF:
        length = words ? m->word[0] : 0;
        if (!words || length > f->reply.size || length % 8)
            break;
        if (length > out->capacity) {
            status = VX_LIMIT;
            break;
        }
        session_copy_out(out->data, c->base + c->half + f->reply.offset, length);
        status = VX_OK;
        break;
    case SESSION_REFUSED:
        status = words ? refusal(m->word[0]) : VX_INVALID;
        break;
    default:
        break;
    }
    if (status == VX_OK) {
        out->size = length;
        out->handles = got;
    } else {
        wire_handles_close(&got);
    }
    return status;
}

// ---- the carriage's operations ----

static enum vx_status client_start(struct wire_client *wire, struct wire_message *request,
                                   uint64_t deadline, struct wire_call *call)
{
    struct session_client *c = (struct session_client *)wire;
    enum vx_status status = session_client_attach(c, deadline);
    if (status != VX_OK)
        return status;
    struct vx_msg m;
    unsigned i;
    status = compose(c, request, true, &m, &i);
    if (status != VX_OK)
        return status;
    status = vx_call_start(c->session, &m, deadline, &call->pending);
    if (status != VX_OK)
        c->flight[i].used = false;
    else {
        call->route[0] = i;
        call->route[1] = c->epoch;
    }
    return status;
}

static enum vx_status client_finish(struct wire_client *wire, struct wire_call *call,
                                    struct wire_message *reply)
{
    struct session_client *c = (struct session_client *)wire;
    // Its memory went with the session it was started on.
    if (call->route[1] != c->epoch)
        return VX_REVOKED;
    struct session_flight *f = &c->flight[call->route[0] % SESSION_CALLS];
    struct vx_msg m;
    enum vx_status status = vx_call_result(call->pending, &m);
    if (status == VX_WOULD_BLOCK)
        return status;
    if (status == VX_OK)
        status = parse(c, f, &m, reply);
    f->used = false;
    return status;
}

static enum vx_status client_call(struct wire_client *wire, struct wire_message *request,
                                  uint64_t deadline, struct wire_message *reply)
{
    struct session_client *c = (struct session_client *)wire;
    may_wait();
    enum vx_status status = session_client_attach(c, deadline);
    if (status != VX_OK)
        return status;
    struct vx_msg m, answer;
    unsigned i;
    status = compose(c, request, false, &m, &i);
    if (status != VX_OK)
        return status;
    status = vx_ipc_call(c->session, &m, &answer, deadline, 0);
    if (status == VX_OK)
        status = parse(c, &c->flight[i], &answer, reply);
    c->flight[i].used = false;
    return status;
}

static void client_cancel(struct wire_client *wire, struct wire_call *call)
{
    struct session_client *c = (struct session_client *)wire;
    vx_call_cancel(call->pending);
    if (call->route[1] == c->epoch)
        c->flight[call->route[0] % SESSION_CALLS].used = false;
}

static const struct wire_client_ops client_ops = {
    .start = client_start, .finish = client_finish, .call = client_call, .cancel = client_cancel};

void session_client_init(struct session_client *c, const struct session_client_config *config)
{
    memset(c, 0, offsetof(struct session_client, tx));
    c->config = *config;
    c->reply_room = SESSION_REPLY_ROOM;
    c->wire = (struct wire_client){.ops = &client_ops, .tx = c->tx, .tx_capacity = sizeof c->tx};
}

// ---- the session's Signal and queue ----

bool session_client_gone(struct session_client *c)
{
    if (c->gone || !c->session.value)
        return c->gone;
    uint64_t bits = 0, mask = c->own_signal ? SESSION_GONE : c->config.gone_bits;
    if (vx_signal_wait(c->signal, mask, 1, 0, &bits) == VX_OK && bits)
        c->gone = true;
    return c->gone;
}

bool session_client_next(struct session_client *c, struct queue_event *out)
{
    return c->session.value && queue_next(&c->events, out);
}

enum vx_status session_client_event(struct session_client *c, const void *ops, void *ctx,
                                    struct queue_event *event)
{
    if (event->kind == QUEUE_LOST)
        return VX_INVALID;
    struct wire_message m = {.data = event->data, .size = event->size, .capacity = event->size};
    return wire_event_dispatch(c->config.protocol, ops, ctx, &m);
}

bool session_client_wait_begin(struct session_client *c)
{
    return !c->session.value || queue_wait_begin(&c->events);
}

void session_client_wait_end(struct session_client *c)
{
    if (c->session.value)
        queue_wait_end(&c->events);
}
