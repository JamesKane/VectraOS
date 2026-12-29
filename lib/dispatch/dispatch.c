// SPDX-License-Identifier: BSD-2-Clause
#include <dispatch/dispatch.h>
#include <rt/string.h>

#if __STDC_HOSTED__
#include <string.h>
#endif

enum { FREE, READY, SIGNAL, CALL, SERVER, EVENTS };

#define WAKE_COOKIE UINT64_MAX
#define EVENTS_AT_ONCE 8
// From one source in one step, so that a busy one leaves room for the rest.
#define DRAIN 32

#if !__STDC_HOSTED__
static uint64_t counter_now(void *ctx)
{
    (void)ctx;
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
#endif

enum vx_status dispatch_init(struct dispatcher *d, const struct dispatch_config *config)
{
    memset(d, 0, offsetof(struct dispatcher, event));
    d->config = *config;
#if !__STDC_HOSTED__
    if (!d->config.now)
        d->config.now = counter_now;
#endif
    enum vx_status status = vx_waitset_create(&d->set);
    if (status == VX_OK)
        status = vx_signal_create(&d->wake);
    if (status == VX_OK)
        status = vx_waitset_watch(d->set, d->wake, 1, WAKE_COOKIE, 0);
    if (status != VX_OK)
        dispatch_close(d);
    return status;
}

void dispatch_close(struct dispatcher *d)
{
    if (d->set.value)
        vx_close(&d->set);
    if (d->wake.value)
        vx_close(&d->wake);
}

// ---- sources ----

static uint64_t cookie_of(const struct dispatcher *d, unsigned i)
{
    return (uint64_t)d->source[i].generation << 8 | i;
}

static int add(struct dispatcher *d, const struct dispatch_source *s)
{
    unsigned i = 0;
    while (i < DISPATCH_SOURCES && d->source[i].kind)
        i++;
    if (i == DISPATCH_SOURCES)
        return -(int)VX_LIMIT;
    uint32_t generation = d->source[i].generation + 1;
    d->source[i] = *s;
    d->source[i].generation = generation;
    enum vx_status status = vx_waitset_watch(d->set, s->handle, s->mask, cookie_of(d, i), 0);
    if (status != VX_OK) {
        d->source[i].kind = FREE;
        return -(int)status;
    }
    return (int)i;
}

void dispatch_remove(struct dispatcher *d, int id)
{
    if (id < 0 || id >= (int)DISPATCH_SOURCES || !d->source[id].kind)
        return;
    // By cookie alone, so that a source already closed goes too.
    vx_waitset_watch(d->set, (struct handle){}, 0, cookie_of(d, (unsigned)id), 0);
    d->source[id].kind = FREE;
}

int dispatch_add(struct dispatcher *d, struct handle source, uint64_t mask,
                 void (*ready)(void *ctx, uint64_t bits), void *ctx)
{
    return add(d,
               &(struct dispatch_source){
                   .kind = READY, .handle = source, .mask = mask, .run.ready = ready, .ctx = ctx});
}

int dispatch_signal(struct dispatcher *d, struct handle signal, uint64_t mask,
                    void (*ready)(void *ctx, uint64_t bits), void *ctx)
{
    return add(d,
               &(struct dispatch_source){
                   .kind = SIGNAL, .handle = signal, .mask = mask, .run.ready = ready, .ctx = ctx});
}

int dispatch_call(struct dispatcher *d, struct handle pending,
                  void (*ready)(void *ctx, uint64_t bits), void *ctx)
{
    return add(d, &(struct dispatch_source){
                      .kind = CALL, .handle = pending, .mask = 1, .run.ready = ready, .ctx = ctx});
}

int dispatch_server(struct dispatcher *d, struct session_server *server)
{
    return add(d,
               &(struct dispatch_source){
                   .kind = SERVER, .handle = server->config.endpoint, .mask = 1, .server = server});
}

int dispatch_events(struct dispatcher *d, struct session_client *client,
                    void (*event)(void *ctx, struct queue_event *event), void (*gone)(void *ctx),
                    void *ctx)
{
    if (!client->session.value)
        return -(int)VX_INVALID;
    uint64_t ring = client->own_signal ? SESSION_RING : client->config.ring_bits;
    uint64_t lost = client->own_signal ? SESSION_GONE : client->config.gone_bits;
    return add(d, &(struct dispatch_source){.kind = EVENTS,
                                            .handle = client->signal,
                                            .mask = ring | lost,
                                            .run.event = event,
                                            .gone = gone,
                                            .ctx = ctx,
                                            .client = client});
}

// ---- timers ----

void dispatch_timer_cancel(struct dispatcher *d, struct dispatch_timer *t)
{
    if (!t->armed)
        return;
    struct dispatch_timer **at = &d->timers;
    while (*at != t)
        at = &(*at)->next;
    *at = t->next;
    t->armed = false;
}

void dispatch_timer_arm(struct dispatcher *d, struct dispatch_timer *t, uint64_t deadline,
                        uint64_t leeway, void (*fire)(struct dispatch_timer *t))
{
    dispatch_timer_cancel(d, t);
    *t = (struct dispatch_timer){
        .deadline = deadline, .leeway = leeway, .fire = fire, .armed = true};
    struct dispatch_timer **at = &d->timers;
    while (*at && (*at)->deadline <= deadline)
        at = &(*at)->next;
    t->next = *at;
    *at = t;
}

static bool run_timers(struct dispatcher *d)
{
    if (!d->timers)
        return false;
    // Those due as of now. One armed again by a firing, for a time already past,
    // is run too, but no more than a burst of them in a step.
    uint64_t now = d->config.now(d->config.ctx);
    unsigned ran = 0;
    for (; ran < DRAIN && d->timers && d->timers->deadline <= now; ran++) {
        struct dispatch_timer *t = d->timers;
        d->timers = t->next;
        t->armed = false;
        session_handler_depth++;
        t->fire(t);
        session_handler_depth--;
    }
    return ran > 0;
}

// ---- the loop ----

enum vx_status dispatch_wake(struct dispatcher *d)
{
    return vx_signal_raise(d->wake, 1);
}

static void drain_events(struct dispatcher *d, unsigned i)
{
    struct dispatch_source *s = &d->source[i];
    uint32_t generation = s->generation;
    bool gone = session_client_gone(s->client);
    for (unsigned n = 0; s->kind == EVENTS && s->generation == generation; n++) {
        // What a server that has gone published before it went is all taken: a
        // queue's worth at most, as it may still be writing.
        if (n == (gone ? QUEUE_SLOTS : DRAIN) || !session_client_next(s->client, &d->event))
            break;
        session_handler_depth++;
        s->run.event(s->ctx, &d->event);
        session_handler_depth--;
    }
    if (s->kind != EVENTS || s->generation != generation)
        return;
    if (gone || s->client->events.ring.broken) {
        void (*tell)(void *) = s->gone;
        void *ctx = s->ctx;
        dispatch_remove(d, (int)i);
        if (tell) {
            session_handler_depth++;
            tell(ctx);
            session_handler_depth--;
        }
    }
}

static void run_source(struct dispatcher *d, unsigned i, uint64_t bits)
{
    struct dispatch_source s = d->source[i];
    switch (s.kind) {
    case SERVER:
        for (unsigned n = 0; n < DRAIN && d->source[i].kind == SERVER; n++) {
            if (session_server_receive(s.server, 1) != VX_OK)
                break;
        }
        return;
    case EVENTS: {
        uint64_t taken = 0;
        // Ring bits only: session_client_gone takes the other.
        uint64_t ring = s.client->own_signal ? SESSION_RING : s.client->config.ring_bits;
        vx_signal_wait(s.handle, ring, 1, 0, &taken);
        drain_events(d, i);
        return;
    }
    case SIGNAL: {
        uint64_t taken = 0;
        if (vx_signal_wait(s.handle, s.mask, 1, 0, &taken) != VX_OK || !taken)
            return;
        bits = taken;
        break;
    }
    case CALL:
        dispatch_remove(d, (int)i);
        break;
    default:
        break;
    }
    session_handler_depth++;
    s.run.ready(s.ctx, bits);
    session_handler_depth--;
}

enum vx_status dispatch_step(struct dispatcher *d, uint64_t deadline)
{
    uint64_t until = deadline, leeway = 0;
    if (d->timers && (!until || d->timers->deadline < until)) {
        until = d->timers->deadline ? d->timers->deadline : 1;
        leeway = d->timers->leeway;
    }
    // Events that came while nobody said it was waiting are not rung for.
    bool pending[DISPATCH_SOURCES] = {};
    for (unsigned i = 0; i < DISPATCH_SOURCES; i++) {
        if (d->source[i].kind != EVENTS)
            continue;
        pending[i] = !session_client_wait_begin(d->source[i].client);
        if (pending[i])
            until = 1;
    }
    struct vx_event events[EVENTS_AT_ONCE];
    uint64_t count = 0;
    enum vx_status status = vx_waitset_wait(d->set, events, EVENTS_AT_ONCE, until, leeway, &count);
    for (unsigned i = 0; i < DISPATCH_SOURCES; i++) {
        if (d->source[i].kind == EVENTS)
            session_client_wait_end(d->source[i].client);
    }
    if (status != VX_OK && status != VX_TIMED_OUT && status != VX_WOULD_BLOCK)
        return status;
    bool ran = false;
    for (uint64_t k = 0; status == VX_OK && k < count; k++) {
        uint64_t cookie = events[k].cookie;
        if (cookie == WAKE_COOKIE) {
            uint64_t bits = 0;
            vx_signal_wait(d->wake, 1, 1, 0, &bits);
            if (d->config.woken) {
                session_handler_depth++;
                d->config.woken(d->config.ctx);
                session_handler_depth--;
            }
            ran = true;
            continue;
        }
        // A callback before this one may have removed it.
        unsigned i = cookie & 0xff;
        if (i >= DISPATCH_SOURCES || !d->source[i].kind || cookie != cookie_of(d, i))
            continue;
        if (events[k].kind & VX_EVENT_GONE) {
            dispatch_remove(d, (int)i);
            continue;
        }
        pending[i] = false;
        run_source(d, i, events[k].bits);
        ran = true;
    }
    for (unsigned i = 0; i < DISPATCH_SOURCES; i++) {
        if (pending[i] && d->source[i].kind == EVENTS) {
            drain_events(d, i);
            ran = true;
        }
    }
    ran = run_timers(d) || ran;
    if (ran)
        return VX_OK;
    // Woken for a timer's leeway, or for a source since removed.
    if (status == VX_OK || (deadline && deadline > 1 && until != deadline))
        return VX_OK;
    return status;
}

enum vx_status dispatch_run(struct dispatcher *d)
{
    d->stop = false;
    while (!d->stop) {
        enum vx_status status = dispatch_step(d, 0);
        if (status != VX_OK && status != VX_TIMED_OUT)
            return status;
    }
    return VX_OK;
}

void dispatch_stop(struct dispatcher *d)
{
    d->stop = true;
}
