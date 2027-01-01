// SPDX-License-Identifier: BSD-2-Clause
// Waiting from user space (M02-1 §7): Signal, Doorbell, address wait, Wait_Set
// and Counter, each status they can give a program; thread_cancel against every
// cancellable wait; and what a peer's death leaves. Exits 0 if all is well.
//
// The program launches itself again as the peer it kills.
#include <bootimg/bootimg.h>
#include <launch/launch.h>
#include <rt/string.h>
#include <stdatomic.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)
// A deadline for what is bound to happen: a timer is armed, as the calls under
// test expect, but beyond the runner's own limit, which is the only watchdog.
// A slow machine ends no wait.
#define NEVER_MS UINT64_C(3600000)
#define PEER_DOORBELL ((enum vx_startup_type)100)
#define PEER_COUNTER ((enum vx_startup_type)101)
#define PEER_MEMORY ((enum vx_startup_type)102)
#define RW (VX_MAP_READ | VX_MAP_WRITE)
#define SOURCES_PER_SET 63 // M01-1 §6

static _Atomic uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("wait-test: line %d failed", __LINE__);                                       \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static uint64_t now(void)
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

// Long enough that only a lost wake meets it.
static uint64_t late(void)
{
    return now() + NEVER_MS * MS;
}

static uint64_t soon(void)
{
    return now() + 2 * MS;
}

static struct handle weaker(struct handle h, uint32_t rights)
{
    struct handle out = {};
    EXPECT(vx_duplicate(h, rights, &out) == VX_OK);
    return out;
}

static struct handle signal_new(void)
{
    struct handle s = {};
    EXPECT(vx_signal_create(&s) == VX_OK);
    return s;
}

static struct handle set_new(void)
{
    struct handle s = {};
    EXPECT(vx_waitset_create(&s) == VX_OK);
    return s;
}

static struct handle endpoint_new(void)
{
    struct handle e = {};
    EXPECT(vx_endpoint_create(&e) == VX_OK);
    return e;
}

static struct handle counter_new(uint64_t value)
{
    struct handle c = {};
    EXPECT(vx_counter_create(value, &c) == VX_OK);
    return c;
}

// Until the thread sleeps in the kernel.
static void asleep(const struct vx_thread *t)
{
    struct vx_thread_status s = {};
    uint64_t end = late();
    while (vx_thread_info(t->handle, &s) == VX_OK && s.state != VX_THREAD_BLOCKED &&
           s.state != VX_THREAD_EXITED && now() < end)
        vx_yield();
    EXPECT(s.state == VX_THREAD_BLOCKED);
}

// ---- one wait, of any kind, on a thread of its own ----

enum kind { ADDR, SIGNAL, COUNTER, SET, CALL, RECV, REPLY_RECV, KINDS };

static _Atomic uint32_t word; // what address waits are on: stays 0

struct wait {
    enum kind kind;
    struct handle object; // signal, counter, wait set or endpoint
};

// The status of one blocking wait with the deadline.
static enum vx_status wait_once(const struct wait *w, uint64_t deadline)
{
    struct vx_msg msg = {.words = 1}, reply;
    struct vx_event event;
    uint64_t got;
    switch (w->kind) {
    case ADDR:
        return vx_addr_wait(&word, 0, deadline, 0, 0);
    case SIGNAL:
        return vx_signal_wait(w->object, 1, deadline, 0, &got);
    case COUNTER:
        return vx_counter_wait(w->object, 100, deadline, 0, &got, nullptr);
    case SET:
        return vx_waitset_wait(w->object, &event, 1, deadline, 0, &got);
    case CALL:
        return vx_ipc_call(w->object, &msg, &reply, deadline, 0);
    default: {
        VX_INCOMING(in);
        enum vx_status status = vx_recv(w->object, &in, deadline, 0);
        if (in.token.value)
            vx_token_drop(&in.token);
        return status;
    }
    }
}

struct sleeper {
    struct wait wait;
    _Atomic uint32_t first;
};

// Waits once with no deadline to speak of; the status is the exit code.
static int sleeps(void *arg)
{
    struct sleeper *s = arg;
    if (s->wait.kind != REPLY_RECV)
        return (int)wait_once(&s->wait, late());
    VX_INCOMING(in);
    EXPECT(vx_recv(s->wait.object, &in, late(), 0) == VX_OK);
    const struct vx_msg m = {.words = 1};
    enum vx_status status = vx_reply_recv(&in.token, &m, s->wait.object, &in, late(), 0);
    EXPECT(!in.token.value);
    return (int)status;
}

static struct wait wait_new(enum kind kind)
{
    struct wait w = {kind, {}};
    if (kind == SIGNAL)
        w.object = signal_new();
    else if (kind == COUNTER)
        w.object = counter_new(0);
    else if (kind == SET)
        w.object = set_new();
    else if (kind != ADDR)
        w.object = endpoint_new();
    return w;
}

static void check_cancel_asleep(void)
{
    for (enum kind k = ADDR; k < KINDS; k++) {
        struct sleeper s = {wait_new(k), 0};
        struct handle pending = {};
        const struct vx_msg m = {.words = 1};
        if (k == REPLY_RECV)
            EXPECT(vx_call_start(s.wait.object, &m, 0, &pending) == VX_OK);
        struct vx_thread t;
        EXPECT(vx_thread_spawn(&t, sleeps, &s, nullptr) == VX_OK);
        if (k == REPLY_RECV) { // replied: now it is in the receive half
            struct vx_msg reply;
            enum vx_status status;
            while ((status = vx_call_result(pending, &reply)) == VX_WOULD_BLOCK)
                vx_yield();
            EXPECT(status == VX_OK);
            EXPECT(vx_close(&pending) == VX_OK);
        }
        asleep(&t);
        EXPECT(vx_thread_cancel(t.handle, 0) == VX_OK);
        int got = vx_thread_join(&t);
        if (got != VX_CANCELED)
            vx_print("wait-test: cancel of kind %u gave %d", (unsigned)k, got);
        EXPECT(got == VX_CANCELED);
        if (s.wait.object.value)
            EXPECT(vx_close(&s.wait.object) == VX_OK);
    }
}

struct marked {
    struct vx_thread thread;
};

// A mark made before the wait: a poll leaves it, the next wait takes it, the one
// after does not see it, and a cleared one is none.
static int marks_itself(void *arg)
{
    struct marked *m = arg;
    struct handle me = m->thread.handle;
    for (enum kind k = ADDR; k < KINDS; k++) {
        if (k == REPLY_RECV)
            continue;
        struct wait w = wait_new(k);
        EXPECT(vx_thread_cancel(me, 0) == VX_OK);
        if (k != CALL) // a call cannot poll
            EXPECT(wait_once(&w, 1) == VX_WOULD_BLOCK);
        EXPECT(vx_thread_cancel(me, 0) == VX_OK); // marks do not count up
        EXPECT(wait_once(&w, late()) == VX_CANCELED);
        if (k == CALL) { // and nothing was sent
            VX_INCOMING(in);
            EXPECT(vx_recv(w.object, &in, 1, 0) == VX_WOULD_BLOCK);
        }
        EXPECT(wait_once(&w, soon()) == VX_TIMED_OUT);
        EXPECT(vx_thread_cancel(me, 0) == VX_OK);
        EXPECT(vx_thread_cancel(me, 1) == VX_OK);
        EXPECT(wait_once(&w, soon()) == VX_TIMED_OUT);
        if (w.object.value) {
            // A call that timed out unreceived is still queued, and goes with it.
            EXPECT(vx_close(&w.object) == VX_OK);
        }
    }
    // The receive half of reply_recv: the reply is given all the same.
    struct handle e = endpoint_new(), pending = {};
    const struct vx_msg msg = {.words = 1};
    struct vx_msg reply;
    VX_INCOMING(in);
    EXPECT(vx_call_start(e, &msg, 0, &pending) == VX_OK);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_OK);
    EXPECT(vx_thread_cancel(me, 0) == VX_OK);
    EXPECT(vx_reply_recv(&in.token, &msg, e, &in, late(), 0) == VX_CANCELED && !in.token.value);
    EXPECT(vx_call_result(pending, &reply) == VX_OK);
    EXPECT(vx_close(&pending) == VX_OK);
    EXPECT(vx_close(&e) == VX_OK);
    return 0;
}

static void check_cancel_marks(void)
{
    static struct marked m;
    EXPECT(vx_thread_spawn(&m.thread, marks_itself, &m, nullptr) == VX_OK);
    EXPECT(vx_thread_join(&m.thread) == 0);
}

// The object's last handle goes under a sleeper.
static void check_closed_under(void)
{
    const enum kind kinds[] = {SIGNAL, SET, RECV};
    for (unsigned i = 0; i < 3; i++) {
        struct sleeper s = {wait_new(kinds[i]), 0};
        struct vx_thread t;
        EXPECT(vx_thread_spawn(&t, sleeps, &s, nullptr) == VX_OK);
        asleep(&t);
        EXPECT(vx_close(&s.wait.object) == VX_OK);
        EXPECT(vx_thread_join(&t) == VX_REVOKED);
    }
    // The receive half of reply_recv, once the reply is given.
    struct sleeper r = {{REPLY_RECV, endpoint_new()}, 0};
    struct handle pending = {};
    const struct vx_msg m = {.words = 1};
    struct vx_msg reply;
    EXPECT(vx_call_start(r.wait.object, &m, 0, &pending) == VX_OK);
    struct vx_thread half;
    EXPECT(vx_thread_spawn(&half, sleeps, &r, nullptr) == VX_OK);
    enum vx_status status;
    while ((status = vx_call_result(pending, &reply)) == VX_WOULD_BLOCK)
        vx_yield();
    EXPECT(status == VX_OK);
    asleep(&half);
    EXPECT(vx_close(&r.wait.object) == VX_OK);
    EXPECT(vx_thread_join(&half) == VX_REVOKED);
    EXPECT(vx_close(&pending) == VX_OK);
    // A queued call, when the endpoint's last REPLY goes.
    struct handle e = endpoint_new();
    struct sleeper s = {{CALL, weaker(e, VX_R_ENDPOINT_CALL)}, 0};
    struct vx_thread t;
    EXPECT(vx_thread_spawn(&t, sleeps, &s, nullptr) == VX_OK);
    asleep(&t);
    EXPECT(vx_close(&e) == VX_OK);
    EXPECT(vx_thread_join(&t) == VX_REVOKED);
    EXPECT(vx_close(&s.wait.object) == VX_OK);
    // And through a badge that is destroyed: the receiver that would take it ends
    // it.
    e = endpoint_new();
    struct handle badge = {};
    EXPECT(vx_badge_create(e, 7, &badge) == VX_OK);
    s = (struct sleeper){{CALL, badge}, 0};
    EXPECT(vx_thread_spawn(&t, sleeps, &s, nullptr) == VX_OK);
    asleep(&t);
    EXPECT(vx_destroy(badge) == VX_OK);
    VX_INCOMING(in);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_OK && in.msg.tag == VX_TAG_BADGE_GONE);
    EXPECT(vx_recv(e, &in, 1, 0) == VX_WOULD_BLOCK);
    EXPECT(vx_thread_join(&t) == VX_REVOKED);
    EXPECT(vx_close(&badge) == VX_OK);
    EXPECT(vx_close(&e) == VX_OK);
}

// ---- Signal and Doorbell ----

static void check_signal(void)
{
    struct handle s = signal_new(), bell = {};
    uint64_t bits = 0;
    EXPECT(vx_signal_wait(s, 0, 1, 0, &bits) == VX_INVALID);
    EXPECT(vx_signal_wait(s, 1, 1, 0, &bits) == VX_WOULD_BLOCK);
    EXPECT(vx_signal_wait(s, 1, now() - MS, 0, &bits) == VX_TIMED_OUT);
    EXPECT(vx_signal_wait(s, 1, soon(), MS, &bits) == VX_TIMED_OUT);
    EXPECT(vx_signal_raise(s, 6) == VX_OK);
    EXPECT(vx_signal_wait(s, 1, 1, 0, &bits) == VX_WOULD_BLOCK);
    EXPECT(vx_signal_wait(s, 3, 1, 0, &bits) == VX_OK && bits == 2);
    EXPECT(vx_signal_wait(s, ~0ull, late(), 0, &bits) == VX_OK && bits == 4);
    struct sleeper w = {{SIGNAL, s}, 0};
    struct vx_thread t;
    EXPECT(vx_thread_spawn(&t, sleeps, &w, nullptr) == VX_OK);
    asleep(&t);
    EXPECT(vx_signal_raise(s, 1) == VX_OK);
    EXPECT(vx_thread_join(&t) == VX_OK);

    EXPECT(vx_doorbell_create(s, 0, 2, &bell) == VX_INVALID);
    EXPECT(vx_doorbell_create(s, 3, 2, &bell) == VX_INVALID);
    EXPECT(vx_doorbell_create(s, 1, 2, &bell) == VX_OK);
    struct handle mute = weaker(bell, VX_R_INSPECT);
    EXPECT(vx_doorbell_ring(mute) == VX_NO_RIGHTS);
    EXPECT(vx_close(&mute) == VX_OK);
    EXPECT(vx_doorbell_ring(bell) == VX_OK);
    EXPECT(vx_signal_wait(s, 3, late(), 0, &bits) == VX_OK && bits == 1);
    EXPECT(vx_close(&bell) == VX_OK); // the last: the gone bits
    EXPECT(vx_signal_wait(s, 3, late(), 0, &bits) == VX_OK && bits == 2);
    EXPECT(vx_close(&s) == VX_OK);
}

// ---- address wait ----

static int owned_wait(void *arg)
{
    return (int)vx_addr_wait(&word, 0, late(), 0, *(uint64_t *)arg);
}

static void check_addr(void)
{
    static _Atomic uint32_t w = 5;
    uint64_t woken = 99;
    EXPECT(vx_addr_wait((char *)&w + 2, 5, 1, 0, 0) == VX_INVALID);
    EXPECT(vx_status_of(VX_SYS(addr_wait, VX_PTR(&w), UINT64_C(1) << 32, 1, 0, 0, 0)) ==
           VX_INVALID);
    EXPECT(vx_addr_wait(&w, 5, 1, 0, vx_thread_id()) == VX_INVALID);
    EXPECT(vx_addr_wait((void *)16, 0, 1, 0, 0) == VX_INVALID);
    static const uint32_t constant = 1;
    EXPECT(vx_addr_wait(&constant, 1, 1, 0, 0) == VX_INVALID); // not writable
    EXPECT(vx_addr_wake((char *)&w + 2, 1, &woken) == VX_INVALID);
    EXPECT(vx_addr_wake((void *)16, 1, &woken) == VX_INVALID);
    EXPECT(vx_addr_wait(&w, 4, late(), 0, 0) == VX_WOULD_BLOCK);
    EXPECT(vx_addr_wait(&w, 5, 1, 0, 0) == VX_WOULD_BLOCK);
    EXPECT(vx_addr_wait(&w, 5, now() - MS, 0, 0) == VX_TIMED_OUT);
    EXPECT(vx_addr_wait(&w, 5, soon(), MS, 0) == VX_TIMED_OUT);
    EXPECT(vx_addr_wait(&w, 5, soon(), 0, UINT64_C(0x123456789)) == VX_TIMED_OUT); // no owner
    EXPECT(vx_addr_wake(&w, 1, &woken) == VX_OK && woken == 0);

    // Three sleepers, woken in parts; one donates to this thread.
    static uint64_t owner[3];
    owner[1] = vx_thread_id();
    struct vx_thread t[3];
    for (unsigned i = 0; i < 3; i++) {
        EXPECT(vx_thread_spawn(&t[i], owned_wait, &owner[i], nullptr) == VX_OK);
        asleep(&t[i]);
    }
    EXPECT(vx_addr_wake(&word, 0, &woken) == VX_OK && woken == 0);
    EXPECT(vx_addr_wake(&word, 1, &woken) == VX_OK && woken == 1);
    EXPECT(vx_thread_join(&t[0]) == VX_OK);
    EXPECT(vx_addr_wake(&word, ~0ull, &woken) == VX_OK && woken == 2);
    EXPECT(vx_thread_join(&t[1]) == VX_OK);
    EXPECT(vx_thread_join(&t[2]) == VX_OK);
}

// ---- Wait_Set ----

static enum vx_status poll_set(struct handle set, struct vx_event *events, uint32_t max,
                               uint64_t *count)
{
    return vx_waitset_wait(set, events, max, 1, 0, count);
}

static int exits_when_told(void *arg)
{
    _Atomic uint32_t *go = arg;
    while (!*go)
        vx_addr_wait(go, 0, late(), 0, 0);
    return 0;
}

static void check_set_arguments(void)
{
    struct handle set = set_new(), s = signal_new(), c = counter_new(0), memory = {};
    struct vx_event events[8];
    uint64_t count = 0;
    EXPECT(vx_mem_create(1, 0, 0, &memory) == VX_OK);
    EXPECT(vx_waitset_watch(set, (struct handle){}, 1, 1, 0) == VX_INVALID);
    EXPECT(vx_waitset_watch(set, s, 1, 1, 5) == VX_INVALID); // a threshold is a counter's
    EXPECT(vx_waitset_watch(set, c, 0, 1, 5) == VX_INVALID);
    EXPECT(vx_waitset_watch(set, memory, 1, 1, 0) == VX_BAD_HANDLE);
    EXPECT(vx_waitset_watch(set, s, 0, 0, 0) == VX_OK); // nothing to remove
    EXPECT(vx_waitset_watch(set, (struct handle){}, 0, 9, 0) == VX_OK);
    EXPECT(poll_set(set, events, 0, &count) == VX_INVALID);
    EXPECT(poll_set(set, events, 9, &count) == VX_INVALID);
    EXPECT(poll_set(set, (struct vx_event *)(uintptr_t)((char *)events + 4), 1, &count) ==
           VX_INVALID);
    EXPECT(poll_set(set, (struct vx_event *)16, 1, &count) == VX_INVALID);
    EXPECT(poll_set(set, events, 8, &count) == VX_WOULD_BLOCK);
    EXPECT(vx_waitset_wait(set, events, 8, now() - MS, 0, &count) == VX_TIMED_OUT);
    EXPECT(vx_waitset_wait(set, events, 8, soon(), MS, &count) == VX_TIMED_OUT);

    // One waiter only.
    struct sleeper w = {{SET, set}, 0};
    struct vx_thread t;
    EXPECT(vx_thread_spawn(&t, sleeps, &w, nullptr) == VX_OK);
    asleep(&t);
    EXPECT(vx_waitset_wait(set, events, 8, late(), 0, &count) == VX_BUSY);
    EXPECT(vx_waitset_wait(set, events, 8, 1, 0, &count) == VX_WOULD_BLOCK);
    EXPECT(vx_waitset_watch(set, s, 1, 1, 0) == VX_OK);
    EXPECT(vx_signal_raise(s, 1) == VX_OK);
    EXPECT(vx_thread_join(&t) == VX_OK);
    EXPECT(vx_close(&set) == VX_OK);
    EXPECT(vx_close(&s) == VX_OK);
    EXPECT(vx_close(&c) == VX_OK);
    EXPECT(vx_close(&memory) == VX_OK);
}

static void check_set_limits(void)
{
    struct handle set = set_new(), s[SOURCES_PER_SET + 1], sets[9];
    for (unsigned i = 0; i <= SOURCES_PER_SET; i++)
        s[i] = signal_new();
    for (unsigned i = 0; i < SOURCES_PER_SET; i++)
        EXPECT(vx_waitset_watch(set, s[i], 1, i, 0) == VX_OK);
    EXPECT(vx_waitset_watch(set, s[SOURCES_PER_SET], 1, 99, 0) == VX_LIMIT);
    EXPECT(vx_waitset_watch(set, s[0], 3, 0, 0) == VX_OK); // replaced, no new one
    EXPECT(vx_waitset_watch(set, s[1], 0, 0, 0) == VX_OK);
    EXPECT(vx_waitset_watch(set, s[SOURCES_PER_SET], 1, 99, 0) == VX_OK);
    for (unsigned i = 0; i < 9; i++)
        sets[i] = set_new();
    // s[1] is in none of them: eight sets take it.
    for (unsigned i = 0; i < 8; i++)
        EXPECT(vx_waitset_watch(sets[i], s[1], 1, 1, 0) == VX_OK);
    EXPECT(vx_waitset_watch(sets[8], s[1], 1, 1, 0) == VX_LIMIT);

    // Ready sources beyond max take turns.
    struct vx_event one;
    uint64_t count = 0, seen = 0;
    EXPECT(vx_signal_raise(s[5], 1) == VX_OK && vx_signal_raise(s[6], 1) == VX_OK);
    for (unsigned i = 0; i < 2; i++) {
        EXPECT(poll_set(set, &one, 1, &count) == VX_OK && count == 1);
        EXPECT(one.cookie == 5 || one.cookie == 6);
        seen |= UINT64_C(1) << (one.cookie & 63);
    }
    EXPECT(seen == (1u << 5 | 1u << 6));
    // Levels: reported until taken.
    uint64_t bits;
    EXPECT(vx_signal_wait(s[5], 1, 1, 0, &bits) == VX_OK);
    EXPECT(vx_waitset_watch(set, (struct handle){}, 0, 6, 0) == VX_OK); // by cookie
    EXPECT(poll_set(set, &one, 1, &count) == VX_WOULD_BLOCK);
    for (unsigned i = 0; i < 9; i++)
        EXPECT(vx_close(&sets[i]) == VX_OK);
    for (unsigned i = 0; i <= SOURCES_PER_SET; i++)
        EXPECT(vx_close(&s[i]) == VX_OK);
    EXPECT(vx_close(&set) == VX_OK);
}

// The one event a gone source gives, then nothing of it.
static void gone_once(struct handle set, uint64_t cookie, uint32_t kind)
{
    struct vx_event events[8];
    uint64_t count = 0;
    EXPECT(vx_waitset_wait(set, events, 8, late(), 0, &count) == VX_OK && count == 1);
    EXPECT(events[0].cookie == cookie && events[0].kind == (kind | VX_EVENT_GONE));
    EXPECT(poll_set(set, events, 8, &count) == VX_WOULD_BLOCK);
}

static void check_set_sources(void)
{
    struct handle set = set_new();
    struct vx_event events[8];
    uint64_t count = 0;

    struct handle s = signal_new();
    EXPECT(vx_waitset_watch(set, s, 1, 1, 0) == VX_OK);
    EXPECT(vx_close(&s) == VX_OK);
    gone_once(set, 1, VX_KIND_SIGNAL);

    struct handle e = endpoint_new(), call = weaker(e, VX_R_ENDPOINT_CALL), pending = {};
    const struct vx_msg m = {.words = 1};
    struct vx_msg reply;
    EXPECT(vx_waitset_watch(set, e, 1, 2, 0) == VX_OK);
    EXPECT(vx_call_start(call, &m, 0, &pending) == VX_OK);
    EXPECT(vx_waitset_watch(set, pending, 1, 3, 0) == VX_OK);
    EXPECT(vx_waitset_wait(set, events, 8, late(), 0, &count) == VX_OK && count == 1 &&
           events[0].cookie == 2 && events[0].kind == VX_KIND_ENDPOINT);
    EXPECT(vx_close(&e) == VX_OK); // the last REPLY: the source and the call end
    uint64_t seen = 0;
    for (uint64_t end = late(); seen != (1u << 2 | 1u << 3) && now() < end;) {
        EXPECT(vx_waitset_wait(set, events, 8, late(), 0, &count) == VX_OK);
        for (uint64_t i = 0; i < count; i++) {
            if (events[i].cookie == 2)
                EXPECT(events[i].kind == (VX_KIND_ENDPOINT | VX_EVENT_GONE));
            seen |= UINT64_C(1) << events[i].cookie;
        }
    }
    EXPECT(vx_call_result(pending, &reply) == VX_REVOKED);
    EXPECT(vx_close(&pending) == VX_OK); // collected, so ended
    for (uint64_t end = late(); poll_set(set, events, 8, &count) == VX_OK && now() < end;)
        vx_yield();
    EXPECT(vx_close(&call) == VX_OK);

    static _Atomic uint32_t go;
    struct vx_thread t;
    EXPECT(vx_thread_spawn(&t, exits_when_told, &go, nullptr) == VX_OK);
    struct handle thread = weaker(t.handle, VX_R_INSPECT);
    EXPECT(vx_waitset_watch(set, thread, 1, 4, 0) == VX_OK);
    EXPECT(poll_set(set, events, 8, &count) == VX_WOULD_BLOCK);
    go = 1;
    EXPECT(vx_addr_wake(&go, 1, nullptr) == VX_OK);
    EXPECT(vx_waitset_wait(set, events, 8, late(), 0, &count) == VX_OK && count == 1 &&
           events[0].cookie == 4 && events[0].kind == VX_KIND_THREAD);
    EXPECT(vx_thread_join(&t) == 0);
    EXPECT(vx_waitset_watch(set, thread, 0, 0, 0) == VX_OK);
    EXPECT(vx_close(&thread) == VX_OK);

    struct handle domain = {};
    EXPECT(vx_domain_create(0, 5, 16, &domain) == VX_OK);
    EXPECT(vx_waitset_watch(set, domain, 1, 5, 0) == VX_OK);
    EXPECT(poll_set(set, events, 8, &count) == VX_WOULD_BLOCK);
    EXPECT(vx_domain_kill(domain, 1) == VX_OK);
    EXPECT(vx_waitset_wait(set, events, 8, late(), 0, &count) == VX_OK && count == 1 &&
           events[0].cookie == 5 && events[0].kind == VX_KIND_DOMAIN);
    EXPECT(vx_close(&domain) == VX_OK);
    EXPECT(vx_close(&set) == VX_OK);
}

// ---- Counter ----

struct threshold {
    struct handle counter;
    uint64_t at, value;
    uint32_t status;
};

static int counts(void *arg)
{
    struct threshold *t = arg;
    return (int)vx_counter_wait(t->counter, t->at, late(), 0, &t->value, &t->status);
}

static void check_counter(void)
{
    struct handle c = counter_new(10), page = {}, set = set_new();
    struct handle watch = weaker(c, VX_R_COUNTER_WAIT | VX_R_INSPECT | VX_R_GRANT);
    uint64_t value = 0;
    uint32_t status = 9;
    EXPECT(vx_counter_wait(c, 10, 1, 0, &value, &status) == VX_OK && value == 10 && !status);
    EXPECT(vx_counter_wait(c, 11, 1, 0, &value, &status) == VX_WOULD_BLOCK);
    EXPECT(vx_counter_wait(c, 11, now() - MS, 0, &value, &status) == VX_TIMED_OUT);
    EXPECT(vx_counter_wait(c, 11, soon(), MS, &value, &status) == VX_TIMED_OUT);
    EXPECT(vx_counter_signal(c, 9, 0) == VX_BUSY);
    EXPECT(vx_counter_signal(c, 10, VX_COUNTER_GONE + 1) == VX_INVALID);
    EXPECT(vx_counter_signal(watch, 11, 0) == VX_NO_RIGHTS);

    EXPECT(vx_counter_page(watch, &page) == VX_OK);
    uint64_t at = 0;
    EXPECT(vx_map(vx_self(), page, 0, VX_PAGE_SIZE, 0, RW, &at) == VX_NO_RIGHTS);
    EXPECT(vx_map(vx_self(), page, 0, VX_PAGE_SIZE, 0, VX_MAP_READ, &at) == VX_OK);
    const volatile struct vx_counter_page *seen = (const void *)(uintptr_t)at;
    EXPECT(seen->value == 10 && seen->status == 0);

    // More sleepers than one step of a walk looks at.
    enum { SLEEPERS = 40 };
    static struct threshold w[SLEEPERS];
    static struct vx_thread t[SLEEPERS];
    const struct vx_thread_options small = {.stack_size = 4096 * 4};
    for (unsigned i = 0; i < SLEEPERS; i++) {
        w[i] = (struct threshold){watch, i < 4 ? 20 : 30, 0, 0};
        EXPECT(vx_thread_spawn(&t[i], counts, &w[i], &small) == VX_OK);
        asleep(&t[i]);
    }
    EXPECT(vx_waitset_watch(set, watch, 1, 1, 25) == VX_OK);
    struct vx_event event;
    uint64_t count = 0;
    EXPECT(poll_set(set, &event, 1, &count) == VX_WOULD_BLOCK);
    EXPECT(vx_counter_signal(c, 20, 0) == VX_OK);
    for (unsigned i = 0; i < 4; i++)
        EXPECT(vx_thread_join(&t[i]) == VX_OK && w[i].value == 20 && w[i].status == 0);
    EXPECT(poll_set(set, &event, 1, &count) == VX_WOULD_BLOCK);
    EXPECT(vx_counter_signal(c, 30, 0) == VX_OK);
    for (unsigned i = 4; i < SLEEPERS; i++)
        EXPECT(vx_thread_join(&t[i]) == VX_OK && w[i].value == 30);
    EXPECT(vx_waitset_wait(set, &event, 1, late(), 0, &count) == VX_OK && event.cookie == 1 &&
           event.kind == VX_KIND_COUNTER);
    EXPECT(seen->value == 30);

    // The status, once; a waiter past the value hears it.
    w[0] = (struct threshold){watch, 1000, 0, 0};
    EXPECT(vx_thread_spawn(&t[0], counts, &w[0], nullptr) == VX_OK);
    asleep(&t[0]);
    EXPECT(vx_counter_signal(c, 31, VX_COUNTER_ERROR) == VX_OK);
    EXPECT(vx_thread_join(&t[0]) == VX_OK && w[0].value == 31 && w[0].status == VX_COUNTER_ERROR);
    EXPECT(vx_counter_signal(c, 32, VX_COUNTER_OK) == VX_BUSY);
    EXPECT(vx_counter_signal(c, 32, 0) == VX_OK);
    EXPECT(vx_close(&c) == VX_OK); // a status set stays
    EXPECT(vx_counter_wait(watch, ~0ull, 1, 0, &value, &status) == VX_OK && value == 32 &&
           status == VX_COUNTER_ERROR);
    EXPECT(vx_close(&watch) == VX_OK);
    EXPECT(seen->value == 32 && seen->status == VX_COUNTER_ERROR); // the page outlives it
    EXPECT(vx_unmap(vx_self(), at, VX_PAGE_SIZE) == VX_OK);
    EXPECT(vx_close(&page) == VX_OK);
    EXPECT(vx_close(&set) == VX_OK);

    // gone, by attenuation of the last handle that may signal.
    c = counter_new(1);
    w[0] = (struct threshold){c, 100, 0, 0};
    EXPECT(vx_thread_spawn(&t[0], counts, &w[0], nullptr) == VX_OK);
    asleep(&t[0]);
    EXPECT(vx_attenuate(c, VX_R_COUNTER_WAIT) == VX_OK);
    EXPECT(vx_thread_join(&t[0]) == VX_OK && w[0].status == VX_COUNTER_GONE && w[0].value == 1);
    EXPECT(vx_close(&c) == VX_OK);
}

// ---- a peer in a domain of its own, and its death ----

static const void *self_elf;
static size_t self_size;

static void find_self(void)
{
    struct handle image = vx_startup_handle(VX_START_BOOT_IMAGE);
    struct vx_info_result info;
    EXPECT(vx_info(image, &info) == VX_OK);
    uint64_t at = 0;
    EXPECT(vx_map(vx_self(), image, 0, info.a * VX_PAGE_SIZE, 0, VX_MAP_READ, &at) == VX_OK);
    struct bootimg_entry entry;
    EXPECT(bootimg_find((const void *)(uintptr_t)at, info.a * VX_PAGE_SIZE, "wait-test", &entry));
    self_elf = entry.data;
    self_size = entry.size;
}

// Signals the counter, rings, writes and wakes the shared word, then sleeps.
static int peer(void)
{
    uint64_t at = 0;
    if (vx_map(vx_self(), vx_startup_handle(PEER_MEMORY), 0, VX_PAGE_SIZE, 0, RW, &at) != VX_OK)
        return 1;
    _Atomic uint32_t *shared = (void *)(uintptr_t)at;
    if (vx_counter_signal(vx_startup_handle(PEER_COUNTER), 5, 0) != VX_OK ||
        vx_doorbell_ring(vx_startup_handle(PEER_DOORBELL)) != VX_OK)
        return 2;
    // Only once the other side sleeps on the word.
    while (atomic_load(shared) != 1)
        vx_yield();
    for (uint64_t woken = 0; !woken;) {
        if (vx_addr_wake(shared, 1, &woken) != VX_OK)
            return 3;
        vx_yield();
    }
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) != VX_OK)
        return 4;
    vx_signal_wait(never, 1, 0, 0, &bits);
    return 5;
}

static void check_peer_death(void)
{
    for (unsigned round = 0; round < 8; round++) {
        struct handle s = signal_new(), bell = {}, c = counter_new(0), memory = {}, set = set_new();
        EXPECT(vx_doorbell_create(s, 1, 2, &bell) == VX_OK);
        EXPECT(vx_mem_create(1, 0, 0, &memory) == VX_OK);
        uint64_t at = 0;
        EXPECT(vx_map(vx_self(), memory, 0, VX_PAGE_SIZE, 0, RW, &at) == VX_OK);
        _Atomic uint32_t *shared = (void *)(uintptr_t)at;
        const struct vx_grant_spec grants[] = {
            {PEER_DOORBELL, bell, VX_R_DOORBELL_RING},
            {PEER_COUNTER, c, VX_R_COUNTER_SIGNAL},
            {PEER_MEMORY, memory, VX_R_MEMORY_MAP_READ | VX_R_MEMORY_MAP_WRITE},
        };
        const struct vx_program program = {.elf = self_elf,
                                           .elf_size = self_size,
                                           .name = "peer",
                                           .authorities = VX_AUTH_LOG,
                                           .max_priority = 32,
                                           .budget_pages = 512,
                                           .grants = grants,
                                           .grant_count = 3};
        struct handle domain = {};
        const char *why = "";
        enum vx_status status = vx_launch(vx_self(), &program, &domain, &why);
        if (status != VX_OK)
            vx_print("wait-test: launch: %s answered %u", why, status);
        EXPECT(status == VX_OK);
        // The peer's handles are the only ones that may ring and signal.
        EXPECT(vx_close(&bell) == VX_OK);
        EXPECT(vx_attenuate(c, VX_R_COUNTER_WAIT) == VX_OK);

        uint64_t bits = 0, value = 0;
        uint32_t counted = 0;
        EXPECT(vx_signal_wait(s, 3, late(), 0, &bits) == VX_OK && bits == 1);
        EXPECT(vx_counter_wait(c, 5, late(), 0, &value, &counted) == VX_OK && value == 5);
        // A wake from another domain, through shared memory.
        atomic_store(shared, 1);
        EXPECT(vx_addr_wait(shared, 1, late(), 0, 0) == VX_OK);

        static struct threshold w;
        w = (struct threshold){c, 100, 0, 0};
        struct vx_thread t;
        EXPECT(vx_thread_spawn(&t, counts, &w, nullptr) == VX_OK);
        asleep(&t);
        EXPECT(vx_waitset_watch(set, c, 1, 1, 100) == VX_OK);
        EXPECT(vx_domain_kill(domain, 1) == VX_OK);
        EXPECT(vx_signal_wait(s, 3, late(), 0, &bits) == VX_OK && bits == 2);
        EXPECT(vx_thread_join(&t) == VX_OK && w.status == VX_COUNTER_GONE && w.value == 5);
        struct vx_event event;
        uint64_t count = 0;
        EXPECT(vx_waitset_wait(set, &event, 1, late(), 0, &count) == VX_OK && event.cookie == 1);
        struct vx_domain_status dead;
        EXPECT(vx_wait_dead(domain, late(), &dead) == VX_OK && dead.cause == VX_CAUSE_KILLED);
        EXPECT(vx_unmap(vx_self(), at, VX_PAGE_SIZE) == VX_OK);
        EXPECT(vx_close(&domain) == VX_OK);
        EXPECT(vx_close(&memory) == VX_OK);
        EXPECT(vx_close(&s) == VX_OK);
        EXPECT(vx_close(&c) == VX_OK);
        EXPECT(vx_close(&set) == VX_OK);
    }
}

int vx_main(void)
{
    const char *name = vx_arg(0);
    if (name && !memcmp(name, "peer", 5))
        return peer();
    check_signal();
    check_addr();
    check_cancel_asleep();
    check_cancel_marks();
    check_closed_under();
    check_set_arguments();
    check_set_limits();
    check_set_sources();
    check_counter();
    find_self();
    check_peer_death();
    return failures ? 1 : 0;
}
