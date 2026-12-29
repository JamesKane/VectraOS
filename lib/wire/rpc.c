// SPDX-License-Identifier: BSD-2-Clause
// Calls, replies and dispatch over a carriage (system §3.3, §3.4).
#include <rt/string.h>
#include <wire/rpc.h>

#if __STDC_HOSTED__
#include <string.h>
#endif

#define POISON 0xdb

void wire_message_release(struct wire_message *m)
{
    wire_handles_close(&m->handles);
}

// ---- client ----

static enum wire_error request(struct wire_client *c, const struct wire_method *method,
                               const void *value, struct wire_handles *handles,
                               struct wire_message *m)
{
    uint32_t txid = 0;
    if (!method->one_way) {
        txid = ++c->txid;
        if (!txid)
            txid = ++c->txid;
    }
    *m = (struct wire_message){.data = c->tx, .capacity = c->tx_capacity};
    return wire_encode(
        m, &(struct wire_header){.txid = txid, .kind = WIRE_REQUEST, .ordinal = method->ordinal},
        method->request, value, handles);
}

static uint32_t txid_of(const struct wire_message *m)
{
    struct wire_header header;
    memcpy(&header, m->data, sizeof header);
    return header.txid;
}

// What a reply says, checked against the call it answers.
static int32_t outcome(const struct wire_method *method, uint32_t txid, struct wire_message *reply,
                       const void **out)
{
    struct wire_header header;
    if (method->one_way)
        return reply->size || reply->handles.count ? -(int32_t)VX_INVALID : 0;
    if (wire_decode_header(reply, &header) || header.kind != WIRE_REPLY || header.txid != txid ||
        header.ordinal != method->ordinal)
        return -(int32_t)VX_INVALID;
    if (header.flags & WIRE_FLAG_ERROR) {
        int32_t code;
        return wire_decode_error(reply, method->errors, &code) ? -(int32_t)VX_INVALID : code;
    }
    void *value;
    if (wire_decode_body(reply, method->reply, &value))
        return -(int32_t)VX_INVALID;
    if (out)
        *out = value;
    return 0;
}

static int32_t checked(const struct wire_method *method, uint32_t txid, struct wire_message *reply,
                       const void **out)
{
    int32_t result = outcome(method, txid, reply, out);
    if (result)
        wire_handles_close(&reply->handles);
    return result;
}

// Makes a reply buffer ready for a carriage to fill.
static void empty(struct wire_message *reply)
{
    wire_handles_close(&reply->handles);
    reply->size = 0;
}

int32_t wire_call_sync(struct wire_client *c, const struct wire_method *method, const void *value,
                       struct wire_handles *handles, struct wire_message *reply, const void **out,
                       uint64_t deadline)
{
    struct wire_message m;
    if (out)
        *out = nullptr;
    empty(reply);
    if (request(c, method, value, handles, &m))
        return -(int32_t)VX_INVALID;
    uint32_t txid = txid_of(&m);
    enum vx_status status = c->ops->call(c, &m, deadline, reply);
    wire_handles_close(&m.handles);
    if (status != VX_OK)
        return -(int32_t)status;
    return checked(method, txid, reply, out);
}

int32_t wire_call_start(struct wire_client *c, const struct wire_method *method, const void *value,
                        struct wire_handles *handles, uint64_t deadline, struct wire_call *call)
{
    struct wire_message m;
    *call = (struct wire_call){};
    if (request(c, method, value, handles, &m))
        return -(int32_t)VX_INVALID;
    call->method = method;
    call->txid = txid_of(&m);
    enum vx_status status = c->ops->start(c, &m, deadline, call);
    wire_handles_close(&m.handles);
    return -(int32_t)status;
}

int32_t wire_call_finish(struct wire_client *c, struct wire_call *call, struct wire_message *reply,
                         const void **out)
{
    if (out)
        *out = nullptr;
    if (!call->pending.value)
        return -(int32_t)VX_BAD_HANDLE;
    empty(reply);
    enum vx_status status = c->ops->finish(c, call, reply);
    if (status == VX_WOULD_BLOCK)
        return -(int32_t)status;
    if (call->pending.value)
        vx_close(&call->pending);
    if (status != VX_OK)
        return -(int32_t)status;
    return checked(call->method, call->txid, reply, out);
}

void wire_call_cancel(struct wire_client *c, struct wire_call *call)
{
    if (!call->pending.value)
        return;
    c->ops->cancel(c, call);
    if (call->pending.value)
        vx_close(&call->pending);
}

// ---- server ----

static enum vx_status send(struct wire_server *s, struct wire_return *to, struct wire_message *m)
{
    enum vx_status status = s->ops->reply(s, to, m);
    to->token.value = 0;
    wire_handles_close(&m->handles);
    return status;
}

static enum vx_status send_error(struct wire_server *s, struct wire_return *to, uint32_t txid,
                                 uint64_t ordinal, int32_t code)
{
    struct wire_message m = {.data = s->tx, .capacity = s->tx_capacity};
    if (wire_encode_error(&m, txid, ordinal, code))
        return VX_INVALID;
    return send(s, to, &m);
}

enum vx_status wire_respond(struct wire_responder *r, const void *reply,
                            struct wire_handles *handles)
{
    if (!r->to.token.value) {
        if (handles)
            wire_handles_close(handles);
        return VX_BAD_HANDLE;
    }
    struct wire_message m = {.data = r->server->tx, .capacity = r->server->tx_capacity};
    enum wire_error error = wire_encode(
        &m,
        &(struct wire_header){.txid = r->txid, .kind = WIRE_REPLY, .ordinal = r->method->ordinal},
        r->method->reply, reply, handles);
    if (error)
        return error == WIRE_BAD_SIZE ? VX_LIMIT : VX_INVALID;
    return send(r->server, &r->to, &m);
}

enum vx_status wire_respond_error(struct wire_responder *r, int32_t code)
{
    if (!r->to.token.value)
        return VX_BAD_HANDLE;
    return send_error(r->server, &r->to, r->txid, r->method->ordinal, code);
}

struct wire_responder wire_responder_keep(struct wire_responder *r)
{
    struct wire_responder kept = *r;
    r->to.token.value = 0;
    return kept;
}

void wire_responder_drop(struct wire_responder *r)
{
    if (r->to.token.value)
        vx_token_drop(&r->to.token);
}

static const struct wire_method *find(const struct wire_method *methods, uint32_t count,
                                      uint64_t ordinal)
{
    for (uint32_t i = 0; i < count; i++) {
        if (methods[i].ordinal == ordinal)
            return &methods[i];
    }
    return nullptr;
}

static void poison(struct wire_message *m)
{
#if VX_DEBUG
    memset(m->data, POISON, m->size);
#else
    (void)m;
#endif
}

enum vx_status wire_dispatch(const struct wire_protocol *p, const void *ops, void *ctx,
                             struct wire_server *s, struct wire_return *to, struct wire_message *m)
{
    struct wire_header header;
    enum vx_status status = VX_INVALID;
    if (wire_decode_header(m, &header) || header.kind != WIRE_REQUEST || header.flags)
        goto done;
    const struct wire_method *method = find(p->methods, p->method_count, header.ordinal);
    if (!method) {
        send_error(s, to, header.txid, header.ordinal, -(int32_t)VX_UNSUPPORTED);
        status = VX_OK;
        goto done;
    }
    if (method->one_way != !header.txid)
        goto done;
    void *body;
    if (wire_decode_body(m, method->request, &body))
        goto done;
    status = VX_OK;
    if (method->one_way) {
        struct wire_message none = {.data = s->tx, .capacity = s->tx_capacity};
        send(s, to, &none); // answered before the method runs (§3.3)
        method->invoke(ops, ctx, body, &m->handles, nullptr);
        goto done;
    }
    struct wire_responder r = {.server = s, .to = *to, .txid = header.txid, .method = method};
    to->token.value = 0;
    if (!method->invoke(ops, ctx, body, &m->handles, &r))
        wire_respond_error(&r, -(int32_t)VX_UNSUPPORTED);
#if VX_DEBUG
    if (r.to.token.value)
        panic("%s: a handler neither replied nor kept the call", p->name);
#endif
    wire_responder_drop(&r);
done:
    wire_handles_close(&m->handles);
    poison(m);
    return status;
}

// ---- events ----

enum wire_error wire_event_encode(struct wire_message *m, const struct wire_method *event,
                                  const void *value)
{
    return wire_encode(m, &(struct wire_header){.kind = WIRE_EVENT, .ordinal = event->ordinal},
                       event->request, value, nullptr);
}

enum vx_status wire_event_dispatch(const struct wire_protocol *p, const void *ops, void *ctx,
                                   struct wire_message *m)
{
    struct wire_header header;
    enum vx_status status = VX_INVALID;
    void *body;
    if (wire_decode_header(m, &header) || header.kind != WIRE_EVENT)
        goto done;
    const struct wire_method *event = find(p->events, p->event_count, header.ordinal);
    if (!event) {
        status = VX_UNSUPPORTED;
        goto done;
    }
    if (wire_decode_body(m, event->request, &body))
        goto done;
    status = event->invoke(ops, ctx, body, &m->handles, nullptr) ? VX_OK : VX_UNSUPPORTED;
done:
    wire_handles_close(&m->handles);
    poison(m);
    return status;
}
