// SPDX-License-Identifier: BSD-2-Clause
#include <setjmp.h>
#include <string.h>
#include "common.h"

static struct world world;

static int32_t echo(struct session_client *c, const uint8_t *data, size_t n, bool *same)
{
    struct wire_message reply = reply_buffer();
    const struct talk_echo_reply *out;
    int32_t result =
        talk_echo(&c->wire, &(struct talk_echo_request){.bytes = {n, data}}, &reply, &out, 0);
    *same = !result && out->bytes.count == n && !memcmp(out->bytes.data, data, n);
    wire_message_release(&reply);
    return result;
}

static struct talk_tally tally(struct session_client *c)
{
    struct wire_message reply = reply_buffer();
    const struct talk_counts_reply *out;
    int32_t result = talk_counts(&c->wire, &reply, &out, 0);
    CHECK(result == 0);
    return result ? (struct talk_tally){} : out->counts;
}

static void test_calls(void)
{
    struct world *w = &world;
    world_init(w);
    unsigned before = vx_fake_handles();
    struct handle badge = badge_of(w, 7);
    connect(w, &w->client, badge, 0);
    // The first call attaches.
    static uint8_t data[TALK_MAX_BYTES];
    for (size_t i = 0; i < sizeof data; i++)
        data[i] = (uint8_t)(i * 31);
    bool same;
    CHECK(echo(&w->client, data, 8, &same) == 0 && same);
    CHECK(w->server.session[0].cookie && w->server.session[0].grant == 7);
    // Around the edge of the words, and well past it.
    for (size_t n = 0; n <= 512; n += 8)
        CHECK(echo(&w->client, data, n, &same) == 0 && same);
    CHECK(echo(&w->client, data, sizeof data, &same) == 0 && same);
    CHECK(echo(&w->client, data, 3, &same) == 0 && same);

    // A handle each way.
    struct handle signal = {};
    CHECK(vx_signal_create(&signal) == VX_OK);
    struct handle copy = {};
    CHECK(vx_duplicate(signal, VX_R_GRANT | VX_R_SIGNAL_RAISE, &copy) == VX_OK);
    struct wire_handles send = {};
    struct talk_pass_request pass = {.thing = wire_put(&send, copy)};
    struct wire_message reply = reply_buffer();
    const struct talk_pass_reply *passed;
    CHECK(talk_pass(&w->client.wire, &pass, &send, &reply, &passed, 0) == 0);
    struct handle back = wire_take(&reply.handles, passed->thing);
    CHECK(back.value && vx_signal_raise(back, 4) == VX_OK);
    uint64_t bits = 0;
    CHECK(vx_signal_wait(signal, 4, 1, 0, &bits) == VX_OK && bits == 4);
    CHECK(vx_close(&back) == VX_OK && vx_close(&signal) == VX_OK);

    // One-way, and a second session's attach by the same grant.
    CHECK(talk_note(&w->client.wire, &(struct talk_note_request){.text = {2, "hi"}}, 0) == 0);
    CHECK(tally(&w->client).notes == 1);
    static struct session_client other;
    connect(w, &other, badge, 0);
    CHECK(session_client_attach(&other, 0) == VX_BUSY);

    // The client leaves: the server is told.
    session_client_close(&w->client);
    pump(w);
    CHECK(!w->server.session[0].cookie && w->server.counts.sessions == 1);
    // And may come back.
    CHECK(echo(&w->client, data, 16, &same) == 0 && same);
    session_client_close(&w->client);
    session_client_close(&other);
    pump(w);
    CHECK(vx_close(&badge) == VX_OK);
    pump(w);
    CHECK(vx_fake_handles() == before);
}

static void test_in_flight(void)
{
    struct world *w = &world;
    world_init(w);
    connect(w, &w->client, w->endpoint, 0);
    struct session_client *c = &w->client;
    CHECK(session_client_attach(c, 0) == VX_OK);
    unsigned before = vx_fake_handles();

    struct wire_call call[TALK_HELD + 1];
    for (uint32_t i = 0; i <= TALK_HELD; i++)
        CHECK(talk_wait_start(&c->wire, &(struct talk_wait_request){.number = i}, 0, &call[i]) ==
              0);
    pump(w);
    CHECK(w->server.counts.held == TALK_HELD);
    struct wire_message reply = reply_buffer();
    const struct talk_wait_reply *out;
    // The one over the server's limit was refused at once.
    CHECK(talk_wait_finish(&c->wire, &call[TALK_HELD], &reply, &out) == TALK_ERROR_REFUSED);
    CHECK(talk_wait_finish(&c->wire, &call[3], &reply, &out) == -(int32_t)VX_WOULD_BLOCK);

    // Answered out of order.
    for (uint32_t i = TALK_HELD; i-- > 2;) {
        CHECK(talk_release(&c->wire, &(struct talk_release_request){.number = i}, &reply, 0) == 0);
        CHECK(talk_wait_finish(&c->wire, &call[i], &reply, &out) == 0 && out->number == i);
    }
    // A held call cancelled: the server is told and drops it.
    wire_call_cancel(&c->wire, &call[0]);
    CHECK(!call[0].pending.value);
    pump(w);
    CHECK(w->server.counts.gone == 1 && w->server.counts.held == 1);
    CHECK(talk_release(&c->wire, &(struct talk_release_request){.number = 0}, &reply, 0) == 0);

    // The server ends the session: the held call ends, and the client sees gone.
    CHECK(!session_client_gone(c));
    CHECK(talk_quit(&c->wire, &reply, 0) == 0);
    CHECK(session_client_gone(c));
    CHECK(w->server.counts.gone == 2 && w->server.counts.held == 0);
    CHECK(talk_wait_finish(&c->wire, &call[1], &reply, &out) == -(int32_t)VX_CANCELED);
    bool same;
    CHECK(echo(c, (const uint8_t *)"x", 1, &same) == -(int32_t)VX_REVOKED);
    pump(w);
    session_client_close(c);
    CHECK(vx_fake_handles() == before - 6); // the session's three at each end
}

static unsigned kernel_told;

static void on_kernel(void *ctx, struct vx_incoming *in)
{
    (void)ctx;
    if (in->msg.tag == VX_TAG_BADGE_GONE && in->cookie == 7)
        kernel_told++;
}

// What is no session's goes to the service; a close ends the calls started
// before it, their room with them.
static void test_edges(void)
{
    struct world *w = &world;
    world_init(w);
    w->server.carriage.config.on_kernel = on_kernel;
    struct handle badge = badge_of(w, 7);
    connect(w, &w->client, badge, 0);
    struct wire_call call;
    CHECK(talk_echo_start(&w->client.wire, &(struct talk_echo_request){.bytes = {400, buffer}}, 0,
                          &call) == 0);
    pump(w);
    session_client_close(&w->client);
    struct wire_message reply = reply_buffer();
    const struct talk_echo_reply *out;
    CHECK(talk_echo_finish(&w->client.wire, &call, &reply, &out) == -(int32_t)VX_REVOKED);
    CHECK(!call.pending.value);
    CHECK(vx_close(&badge) == VX_OK);
    pump(w);
    CHECK(kernel_told == 1);
}

static void test_halves(void)
{
    struct world *w = &world;
    world_init(w);
    // The smallest halves: a reply too big for its room is refused, and a
    // request too big for its half never leaves.
    connect(w, &w->client, w->endpoint, SESSION_HALF_MIN);
    static uint8_t data[TALK_MAX_BYTES];
    bool same;
    CHECK(echo(&w->client, data, 4000, &same) == 0 && same);
    CHECK(echo(&w->client, data, 4096, &same) == -(int32_t)VX_LIMIT);
    CHECK(echo(&w->client, data, 3000, &same) == 0 && same);
    // Started calls share the half: each takes its own room.
    w->client.reply_room = 1024;
    struct wire_call call[5];
    for (unsigned i = 0; i < 4; i++)
        CHECK(talk_echo_start(&w->client.wire, &(struct talk_echo_request){.bytes = {600, data}}, 0,
                              &call[i]) == 0);
    CHECK(talk_echo_start(&w->client.wire, &(struct talk_echo_request){.bytes = {600, data}}, 0,
                          &call[4]) == -(int32_t)VX_LIMIT);
    pump(w);
    for (unsigned i = 0; i < 4; i++) {
        struct wire_message reply = reply_buffer();
        const struct talk_echo_reply *out;
        CHECK(talk_echo_finish(&w->client.wire, &call[i], &reply, &out) == 0 &&
              out->bytes.count == 600);
    }
    session_client_close(&w->client);
    static struct session_client wrong;
    connect(w, &wrong, w->endpoint, 5000);
    CHECK(session_client_attach(&wrong, 0) == VX_INVALID);
    // Another protocol: by its hash.
    static struct wire_protocol other;
    static const uint8_t hash[32] = {1};
    other = talk_protocol;
    other.schema_hash = hash;
    connect(w, &wrong, w->endpoint, 0);
    wrong.config.protocol = &other;
    CHECK(session_client_attach(&wrong, 0) == VX_UNSUPPORTED);
}

struct heard {
    uint32_t ticks, next, lost, level, levels;
};

static void tick(void *ctx, const struct talk_tick_event *event)
{
    struct heard *h = ctx;
    CHECK(event->number == h->next);
    h->next++;
    h->ticks++;
}

static void level(void *ctx, const struct talk_level_event *event)
{
    struct heard *h = ctx;
    h->level = event->value;
    h->levels++;
}

static const struct talk_event_ops heard_ops = {.tick = tick, .level = level};

static void drain(struct session_client *c, struct heard *h)
{
    static struct queue_event event;
    while (session_client_next(c, &event)) {
        if (event.kind == QUEUE_LOST)
            h->lost++;
        else
            CHECK(session_client_event(c, &heard_ops, h, &event) == VX_OK);
    }
}

static void post(struct session_client *c, uint32_t edges, uint32_t states)
{
    struct wire_message reply = reply_buffer();
    CHECK(talk_post(&c->wire, &(struct talk_post_request){.edges = edges, .states = states}, &reply,
                    0) == 0);
}

static void test_events(void)
{
    struct world *w = &world;
    world_init(w);
    // Queued before the session, and there when it is.
    for (uint32_t i = 0; i < 3; i++)
        talk_server_early(&w->server, i);
    connect(w, &w->client, w->endpoint, 0);
    CHECK(session_client_attach(&w->client, 0) == VX_OK);
    struct heard h = {};
    drain(&w->client, &h);
    CHECK(h.ticks == 3 && !h.lost);

    // Latest wins, however far behind the reader is.
    h = (struct heard){};
    post(&w->client, 0, 500);
    drain(&w->client, &h);
    CHECK(h.levels == 1 && h.level == 499);
    post(&w->client, 5, 2);
    drain(&w->client, &h);
    CHECK(h.ticks == 5 && h.levels == 2 && h.level == 1);

    // Edges are counted until there is no room: then one LOST.
    h = (struct heard){};
    post(&w->client, 200, 3);
    drain(&w->client, &h);
    CHECK(h.lost == 1 && h.ticks == QUEUE_SLOTS - QUEUE_STATES - 1 && h.level == 2);
    h = (struct heard){};
    post(&w->client, 2, 0);
    drain(&w->client, &h);
    CHECK(h.ticks == 2 && !h.lost);

    // The server rings only a sleeper.
    uint64_t bits = 0;
    CHECK(vx_signal_wait(w->client.signal, SESSION_RING, 1, 0, &bits) == VX_WOULD_BLOCK);
    CHECK(session_client_wait_begin(&w->client));
    post(&w->client, 1, 0);
    CHECK(vx_signal_wait(w->client.signal, SESSION_RING, 1, 0, &bits) == VX_OK);
    session_client_wait_end(&w->client);
    CHECK(!session_client_wait_begin(&w->client)); // one is there
    session_client_close(&w->client);
}

// ---- the dispatcher ----

struct run {
    struct dispatcher d;
    uint64_t now;
    unsigned woken, fired, called, signalled, gone;
    struct wire_client *wire;
    struct wire_call *call;
    struct dispatch_timer timer, again;
    struct heard heard;
    int32_t result;
};

static uint64_t clock_of(void *ctx)
{
    return ((struct run *)ctx)->now;
}

static void woken(void *ctx)
{
    ((struct run *)ctx)->woken++;
}

static struct run run;

static void fired(struct dispatch_timer *t)
{
    (void)t;
    run.fired++;
}

static void fired_again(struct dispatch_timer *t)
{
    if (++run.fired < 5)
        dispatch_timer_arm(&run.d, t, run.now + 10, 0, fired_again);
}

static void replied(void *ctx, uint64_t bits)
{
    (void)bits;
    struct run *r = ctx;
    struct wire_message reply = reply_buffer();
    const struct talk_wait_reply *out;
    r->result = talk_wait_finish(r->wire, r->call, &reply, &out);
    r->called++;
}

static void signalled(void *ctx, uint64_t bits)
{
    ((struct run *)ctx)->signalled += (unsigned)bits;
}

static void event(void *ctx, struct queue_event *e)
{
    struct run *r = ctx;
    if (e->kind != QUEUE_LOST)
        session_client_event(&world.client, &heard_ops, &r->heard, e);
}

static void gone(void *ctx)
{
    ((struct run *)ctx)->gone++;
}

static void test_dispatcher(void)
{
    struct world *w = &world;
    world_init(w);
    run = (struct run){.now = 1000};
    CHECK(dispatch_init(&run.d, &(struct dispatch_config){
                                    .now = clock_of, .woken = woken, .ctx = &run}) == VX_OK);
    CHECK(dispatch_step(&run.d, 1) == VX_WOULD_BLOCK);

    CHECK(dispatch_wake(&run.d) == VX_OK);
    CHECK(dispatch_step(&run.d, 1) == VX_OK && run.woken == 1);

    dispatch_timer_arm(&run.d, &run.timer, 2000, 0, fired);
    CHECK(dispatch_step(&run.d, 1) == VX_WOULD_BLOCK && !run.fired);
    run.now = 2000;
    CHECK(dispatch_step(&run.d, 1) == VX_OK && run.fired == 1);
    dispatch_timer_arm(&run.d, &run.timer, 2500, 0, fired);
    dispatch_timer_cancel(&run.d, &run.timer);
    run.now = 3000;
    CHECK(dispatch_step(&run.d, 1) == VX_WOULD_BLOCK && run.fired == 1);
    run.fired = 0;
    dispatch_timer_arm(&run.d, &run.again, run.now, 0, fired_again);
    for (unsigned i = 0; i < 10; i++, run.now += 10)
        dispatch_step(&run.d, 1);
    CHECK(run.fired == 5);

    struct handle signal = {};
    CHECK(vx_signal_create(&signal) == VX_OK);
    int id = dispatch_signal(&run.d, signal, 6, signalled, &run);
    CHECK(id >= 0 && vx_signal_raise(signal, 4) == VX_OK);
    CHECK(dispatch_step(&run.d, 1) == VX_OK && run.signalled == 4);
    CHECK(dispatch_step(&run.d, 1) == VX_WOULD_BLOCK);
    dispatch_remove(&run.d, id);
    CHECK(vx_signal_raise(signal, 4) == VX_OK && dispatch_step(&run.d, 1) == VX_WOULD_BLOCK);

    // The server, and a client's call and events, in the one loop.
    CHECK(dispatch_server(&run.d, &w->server.carriage) >= 0);
    connect(w, &w->client, w->endpoint, 0);
    CHECK(session_client_attach(&w->client, 0) == VX_OK);
    CHECK(dispatch_events(&run.d, &w->client, event, gone, &run) >= 0);
    struct wire_call call;
    run.wire = &w->client.wire;
    run.call = &call;
    CHECK(talk_wait_start(&w->client.wire, &(struct talk_wait_request){.number = 9}, 0, &call) ==
          0);
    CHECK(dispatch_call(&run.d, call.pending, replied, &run) >= 0);
    CHECK(dispatch_step(&run.d, 1) == VX_OK && w->server.counts.held == 1 && !run.called);
    struct wire_call release;
    CHECK(talk_release_start(&w->client.wire, &(struct talk_release_request){.number = 9}, 0,
                             &release) == 0);
    struct wire_call post_call;
    CHECK(talk_post_start(&w->client.wire, &(struct talk_post_request){.edges = 4, .states = 4}, 0,
                          &post_call) == 0);
    for (unsigned i = 0; i < 4; i++)
        dispatch_step(&run.d, 1);
    CHECK(run.called == 1 && run.result == 0);
    CHECK(run.heard.ticks == 4 && run.heard.level == 3);
    wire_call_cancel(&w->client.wire, &release);
    wire_call_cancel(&w->client.wire, &post_call);
    session_end(&w->server.session[0]);
    for (unsigned i = 0; i < 3; i++)
        dispatch_step(&run.d, 1);
    CHECK(run.gone == 1);
    session_client_close(&w->client);
    dispatch_close(&run.d);
    CHECK(vx_close(&signal) == VX_OK);
}

// A handler may not wait for another service: debug builds stop it.
static jmp_buf panicked;

static void jump(void)
{
    longjmp(panicked, 1);
}

static void waits(void *ctx, uint64_t bits)
{
    (void)ctx;
    (void)bits;
    struct wire_message reply = reply_buffer();
    talk_quit(&world.client.wire, &reply, 0);
}

static void test_blocking_in_a_handler(void)
{
#if VX_DEBUG
    struct world *w = &world;
    world_init(w);
    connect(w, &w->client, w->endpoint, 0);
    CHECK(session_client_attach(&w->client, 0) == VX_OK);
    static struct dispatcher d;
    CHECK(dispatch_init(&d, &(struct dispatch_config){.now = clock_of, .ctx = &run}) == VX_OK);
    struct handle signal = {};
    CHECK(vx_signal_create(&signal) == VX_OK);
    CHECK(dispatch_signal(&d, signal, 1, waits, nullptr) >= 0);
    CHECK(vx_signal_raise(signal, 1) == VX_OK);
    vx_fake_on_panic(jump);
    bool caught = setjmp(panicked);
    if (!caught)
        dispatch_step(&d, 1);
    CHECK(caught);
    session_handler_depth = 0;
    vx_fake_on_panic(nullptr);
#endif
}

int main(void)
{
    test_calls();
    test_in_flight();
    test_edges();
    test_halves();
    test_events();
    test_dispatcher();
    test_blocking_in_a_handler();
    return TEST_RESULT();
}
