// SPDX-License-Identifier: BSD-2-Clause
// Generated stubs and dispatch over a carriage in memory, on the fake kernel: a
// call's bytes go through a shared slot, its handles and token through the fake's
// messages. The real carriage (system §3.3) is not this.
#include <setjmp.h>
#include <rt/test.h>
#include <sysfake/fake.h>
#include "values.h"

enum { SLOTS = 4 };

struct slot {
    uint8_t request[WIRE_MAX] __attribute__((aligned(8)));
    uint8_t reply[WIRE_MAX] __attribute__((aligned(8)));
    size_t reply_size;
};

struct loop {
    struct wire_client client;
    struct wire_server server;
    struct handle endpoint;
    struct slot slot[SLOTS];
    unsigned next;
    uint8_t client_tx[WIRE_MAX] __attribute__((aligned(8)));
    uint8_t server_tx[WIRE_MAX] __attribute__((aligned(8)));
    enum vx_status dispatched; // of the last request
    vx_handle gone;            // the token a CALL_GONE named
    // The test's server.
    struct all_test_server_ops ops;
    const uint8_t *seen; // a view from the last request
    struct all_test_batch_responder batch;
    struct all_test_echo_responder echo;
    unsigned notes;
};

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

static enum vx_status loop_start(struct wire_client *c, struct wire_message *request,
                                 uint64_t deadline, struct wire_call *call)
{
    struct loop *l = (struct loop *)c;
    unsigned s = l->next++ % SLOTS;
    memcpy(l->slot[s].request, request->data, request->size);
    struct vx_msg msg = to_words(s, request);
    call->route[0] = s;
    return vx_call_start(l->endpoint, &msg, deadline, &call->pending);
}

static enum vx_status collect(struct loop *l, const struct vx_msg *msg, struct wire_message *reply)
{
    if (msg->tag > reply->capacity)
        return VX_LIMIT;
    from_words(reply, msg, l->slot[msg->word[0]].reply);
    return VX_OK;
}

static enum vx_status loop_finish(struct wire_client *c, struct wire_call *call,
                                  struct wire_message *reply)
{
    struct vx_msg msg;
    enum vx_status status = vx_call_result(call->pending, &msg);
    return status == VX_OK ? collect((struct loop *)c, &msg, reply) : status;
}

static enum vx_status loop_call(struct wire_client *c, struct wire_message *request,
                                uint64_t deadline, struct wire_message *reply)
{
    struct loop *l = (struct loop *)c;
    unsigned s = l->next++ % SLOTS;
    memcpy(l->slot[s].request, request->data, request->size);
    struct vx_msg msg = to_words(s, request), answer;
    enum vx_status status = vx_ipc_call(l->endpoint, &msg, &answer, deadline, 0);
    return status == VX_OK ? collect(l, &answer, reply) : status;
}

static void loop_cancel(struct wire_client *c, struct wire_call *call)
{
    (void)c;
    vx_call_cancel(call->pending);
}

static enum vx_status loop_reply(struct wire_server *s, struct wire_return *to,
                                 struct wire_message *reply)
{
    struct loop *l = (struct loop *)((uint8_t *)s - offsetof(struct loop, server));
    memcpy(l->slot[to->route[0]].reply, reply->data, reply->size);
    struct vx_msg msg = to_words((unsigned)to->route[0], reply);
    return vx_reply(&to->token, &msg);
}

// Takes what is waiting on the endpoint, as the dispatcher will.
static void serve(struct loop *l, struct handle endpoint)
{
    for (;;) {
        VX_INCOMING(in);
        if (vx_recv(endpoint, &in, 1, 0) != VX_OK)
            return;
        if (in.flags & VX_RECEIVED_KERNEL) {
            if (in.msg.tag == VX_TAG_CALL_GONE)
                l->gone = (vx_handle)in.msg.word[0];
            continue;
        }
        static uint8_t private[WIRE_MAX] __attribute__((aligned(8)));
        struct wire_message m = {.data = private, .capacity = WIRE_MAX};
        from_words(&m, &in.msg, l->slot[in.msg.word[0]].request);
        struct wire_return to = {.token = vx_token_keep(&in.token), .route = {in.msg.word[0]}};
        l->dispatched = all_test_dispatch(&l->ops, l, &l->server, &to, &m);
        if (to.token.value)
            vx_token_drop(&to.token);
    }
}

static void serve_call(void *ctx, struct handle endpoint)
{
    serve(ctx, endpoint);
}

// ---- the server ----

static void on_echo(void *ctx, const struct all_test_echo_request *request,
                    struct all_test_echo_responder *responder)
{
    struct loop *l = ctx;
    l->seen = (const uint8_t *)request->all.text.data;
    if (request->all.u4 == 1) { // later
        l->echo = all_test_echo_keep(responder);
        return;
    }
    if (request->all.u4 == 2) {
        CHECK(all_test_echo_fail(responder, ALL_PROBLEM_REFUSED) == VX_OK);
        return;
    }
    if (request->all.u4 == 3) { // a reply that cannot be encoded, then an error
        struct all_test_echo_reply bad = {.all = request->all};
        bad.all.color = (enum all_color)0;
        CHECK(all_test_echo_respond(responder, &bad) == VX_INVALID);
        CHECK(all_test_echo_fail(responder, -(int32_t)VX_NO_MEMORY) == VX_OK);
        CHECK(all_test_echo_fail(responder, ALL_PROBLEM_REFUSED) == VX_BAD_HANDLE);
        return;
    }
    struct all_test_echo_reply reply = {.all = request->all};
    CHECK(all_test_echo_respond(responder, &reply) == VX_OK);
}

static void on_take(void *ctx, const struct all_test_take_request *request,
                    struct wire_handles *handles, struct all_test_take_responder *responder)
{
    (void)ctx;
    CHECK(request->first.slot && !request->maybe.slot && request->holder->number == 6);
    // One handle goes back; the holder's is left, and closed for us.
    struct wire_handles out = {};
    struct all_test_take_reply reply = {.number = 7};
    reply.back = wire_put(&out, wire_take(handles, request->first));
    CHECK(all_test_take_respond(responder, &reply, &out) == VX_OK);
}

static void on_nothing(void *ctx, struct all_test_nothing_responder *responder)
{
    (void)ctx;
    CHECK(all_test_nothing_respond(responder) == VX_OK);
}

static void on_note(void *ctx, const struct all_test_note_request *request)
{
    struct loop *l = ctx;
    CHECK(request->text.count == 4);
    l->notes++;
}

static void on_batch(void *ctx, const struct node_batch_request *request,
                     struct all_test_batch_responder *responder)
{
    struct loop *l = ctx;
    CHECK(request->ops.count == 2 && request->ops.data[0].tag == NODE_OP_WALK);
    CHECK(request->ops.data[0].walk->names.count == 2);
    CHECK(request->ops.data[1].tag == NODE_OP_CLUNK && request->ops.data[1].clunk->fid == 1);
    l->batch = all_test_batch_keep(responder);
}

static struct loop loop;
static uint8_t reply_buffer[WIRE_MAX] __attribute__((aligned(8)));
static struct wire_message reply = {.data = reply_buffer, .capacity = sizeof reply_buffer};

static void open_loop(void)
{
    static const struct wire_client_ops client = {loop_start, loop_finish, loop_call, loop_cancel};
    static const struct wire_server_ops server = {loop_reply};
    vx_fake_reset();
    memset(&loop, 0, sizeof loop);
    loop.client =
        (struct wire_client){.ops = &client, .tx = loop.client_tx, .tx_capacity = WIRE_MAX};
    loop.server =
        (struct wire_server){.ops = &server, .tx = loop.server_tx, .tx_capacity = WIRE_MAX};
    loop.ops = (struct all_test_server_ops){.batch = on_batch,
                                            .echo = on_echo,
                                            .take = on_take,
                                            .nothing = on_nothing,
                                            .note = on_note};
    CHECK(vx_endpoint_create(&loop.endpoint) == VX_OK);
    vx_fake_serve(loop.endpoint, serve_call, &loop);
    reply.handles = (struct wire_handles){};
}

static void close_loop(void)
{
    wire_message_release(&reply);
    CHECK(vx_close(&loop.endpoint) == VX_OK);
    CHECK(vx_fake_handles() == 0);
}

static struct all_test_echo_request echo_request(uint32_t how)
{
    struct all_test_echo_request request = {.all = *everything()};
    request.all.u4 = how;
    return request;
}

static void test_synchronous(void)
{
    open_loop();
    struct wire_client *c = &loop.client;
    struct all_test_echo_request request = echo_request(0);
    const struct all_test_echo_reply *answer;
    CHECK(all_test_echo(c, &request, &reply, &answer, 0) == 0);
    CHECK(answer && answer->all.shapes.count == 4 && answer->all.u4 == 0);
    CHECK(answer->all.shapes.data[1].circle->radius == 42);
#if VX_DEBUG
    // The server's views are poisoned once the handler has returned.
    CHECK(*loop.seen == 0xdb);
#endif
    request = echo_request(2);
    CHECK(all_test_echo(c, &request, &reply, &answer, 0) == ALL_PROBLEM_REFUSED && !answer);
    request = echo_request(3);
    CHECK(all_test_echo(c, &request, &reply, &answer, 0) == -(int32_t)VX_NO_MEMORY);
    // Kept, and the fake's synchronous call cannot wait for it.
    request = echo_request(1);
    CHECK(all_test_echo(c, &request, &reply, &answer, 0) == -(int32_t)VX_TIMED_OUT);
    wire_responder_drop(&loop.echo.base);
    CHECK(all_test_nothing(c, &reply, 0) == 0);
    struct all_test_note_request note = {STR("note")};
    CHECK(all_test_note(c, &note, 0) == 0 && loop.notes == 1);
    // A method the server has no handler for, and one it does not know.
    loop.ops.nothing = nullptr;
    CHECK(all_test_nothing(c, &reply, 0) == -(int32_t)VX_UNSUPPORTED);
    struct wire_method unknown = {.ordinal = 5};
    CHECK(wire_call_sync(c, &unknown, nullptr, nullptr, &reply, nullptr, 0) ==
          -(int32_t)VX_UNSUPPORTED);
    close_loop();
}

static void test_handles(void)
{
    open_loop();
    struct wire_handles handles = {};
    struct all_holder holder = {.number = 6};
    struct all_test_take_request request = {.holder = &holder};
    struct handle first, second;
    CHECK(vx_endpoint_create(&first) == VX_OK);
    CHECK(vx_endpoint_create(&second) == VX_OK);
    request.first = wire_put(&handles, first);
    holder.kept = wire_put(&handles, second);
    const struct all_test_take_reply *answer;
    CHECK(all_test_take(&loop.client, &request, &handles, &reply, &answer, 0) == 0);
    CHECK(answer->number == 7);
    struct handle back = wire_take(&reply.handles, answer->back);
    CHECK(back.value && vx_close(&back) == VX_OK);
    // A request that cannot be built keeps no handle.
    CHECK(vx_endpoint_create(&first) == VX_OK);
    request.first = wire_put(&handles, first);
    CHECK(all_test_take(&loop.client, &request, &handles, &reply, &answer, 0) ==
          -(int32_t)VX_INVALID);
    close_loop();
}

// Several calls in flight, answered out of order; a cancelled one.
static void test_pending(void)
{
    open_loop();
    struct wire_client *c = &loop.client;
    struct all_test_echo_request request = echo_request(1);
    struct wire_call echo, batch;
    const struct all_test_echo_reply *answer;
    CHECK(all_test_echo_start(c, &request, 0, &echo) == 0 && echo.pending.value);
    CHECK(all_test_echo_finish(c, &echo, &reply, &answer) == -(int32_t)VX_WOULD_BLOCK);
    serve(&loop, loop.endpoint);
    struct all_test_echo_responder held = loop.echo;

    static const struct wire_string names[] = {STR("a"), STR("b")};
    static const struct node_op_walk walk = {.from = 0, .to = 1, .names = {2, names}};
    static const struct node_op_clunk clunk = {1};
    static const struct node_op ops[] = {{.tag = NODE_OP_WALK, .walk = &walk},
                                         {.tag = NODE_OP_CLUNK, .clunk = &clunk}};
    struct node_batch_request b = {.ops = {2, ops}};
    CHECK(all_test_batch_start(c, &b, 0, &batch) == 0);
    serve(&loop, loop.endpoint);

    static const struct node_outcome outcomes[] = {{.tag = NODE_OUTCOME_CLUNK}};
    static const struct node_failure failure = {1, NODE_ERROR_NOT_FOUND};
    struct node_batch_reply done = {.results = {1, outcomes}, .failure = &failure};
    CHECK(all_test_batch_respond(&loop.batch, &done, nullptr) == VX_OK);
    const struct node_batch_reply *got;
    CHECK(all_test_batch_finish(c, &batch, &reply, &got) == 0 && !batch.pending.value);
    CHECK(got->results.count == 1 && got->failure->code == NODE_ERROR_NOT_FOUND);
    CHECK(!got->handle.slot);
    CHECK(all_test_batch_finish(c, &batch, &reply, &got) == -(int32_t)VX_BAD_HANDLE);

    wire_call_cancel(c, &echo);
    CHECK(!echo.pending.value);
    serve(&loop, loop.endpoint);
    CHECK(loop.gone == held.base.to.token.value);
    wire_responder_drop(&held.base);
    close_loop();
}

static void test_malformed(void)
{
    open_loop();
    // An empty body for a method that has one (attach_ring, the second): the
    // carriage keeps the token, to refuse the request.
    struct wire_method odd = {.ordinal = all_test_methods[1].ordinal};
    CHECK(wire_call_sync(&loop.client, &odd, nullptr, nullptr, &reply, nullptr, 0) ==
          -(int32_t)VX_CANCELED);
    CHECK(loop.dispatched == VX_INVALID);
    // A one-way ordinal sent as a call.
    for (uint32_t i = 0; i < all_test_protocol.method_count; i++) {
        if (!all_test_methods[i].one_way)
            continue;
        odd.ordinal = all_test_methods[i].ordinal;
        CHECK(wire_call_sync(&loop.client, &odd, nullptr, nullptr, &reply, nullptr, 0) ==
              -(int32_t)VX_CANCELED);
    }
    close_loop();
}

static unsigned ticks, changes;

static void on_tick(void *ctx, const struct all_test_tick_event *event)
{
    (void)ctx;
    CHECK(event->seq == 4 && !event->text.data && event->shapes.count == 1);
    ticks++;
}

static void on_changed(void *ctx, const struct node_changed_event *event)
{
    (void)ctx;
    CHECK(event->kind == NODE_CHANGE_KIND_REMOVED && event->name.count == 1);
    changes++;
}

static void test_events(void)
{
    static uint8_t data[1024] __attribute__((aligned(8)));
    struct wire_message m = {.data = data, .capacity = sizeof data};
    static const struct all_shape dot = {.tag = ALL_SHAPE_DOT};
    struct all_test_tick_event tick = {.seq = 4, .shapes = {1, &dot}};
    struct node_changed_event changed = {.kind = NODE_CHANGE_KIND_REMOVED, .name = STR("x")};
    const struct all_test_event_ops ops = {.changed = on_changed, .tick = on_tick};
    CHECK(!all_test_tick_encode(&m, &tick));
    CHECK(all_test_event_dispatch(&ops, nullptr, &m) == VX_OK && ticks == 1);
    CHECK(!all_test_changed_encode(&m, &changed));
    CHECK(all_test_event_dispatch(&ops, nullptr, &m) == VX_OK && changes == 1);
    CHECK(!all_test_changed_encode(&m, &changed));
    const struct all_test_event_ops none = {};
    CHECK(all_test_event_dispatch(&none, nullptr, &m) == VX_UNSUPPORTED);
    CHECK(!all_test_changed_encode(&m, &changed));
    data[4] = WIRE_REQUEST;
    CHECK(all_test_event_dispatch(&ops, nullptr, &m) == VX_INVALID);
}

// Composed methods keep their ordinals, and the fingerprints differ.
static void test_composition(void)
{
    CHECK(all_test_protocol.method_count == node_protocol.method_count + 4);
    for (uint32_t i = 0; i < node_protocol.method_count; i++)
        CHECK(all_test_methods[i].ordinal == node_methods[i].ordinal);
    CHECK(memcmp(all_test_schema_hash, node_schema_hash, 32) != 0);
}

#if VX_DEBUG
static jmp_buf panicked;

static void jump(void)
{
    longjmp(panicked, 1);
}

static void forget(void *ctx, struct all_test_nothing_responder *responder)
{
    (void)ctx;
    (void)responder;
}
#endif

// Debug builds catch a handler that loses a call.
static void test_lost_call(void)
{
#if VX_DEBUG
    open_loop();
    loop.ops.nothing = forget;
    vx_fake_on_panic(jump);
    if (!setjmp(panicked)) {
        all_test_nothing(&loop.client, &reply, 0);
        CHECK(false);
    }
    vx_fake_on_panic(nullptr);
    vx_fake_reset();
#endif
}

int main(void)
{
    test_synchronous();
    test_handles();
    test_pending();
    test_malformed();
    test_events();
    test_composition();
    test_lost_call();
    return TEST_RESULT();
}
