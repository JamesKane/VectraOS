// SPDX-License-Identifier: BSD-2-Clause
// Blocking, Signal, Doorbell, address wait, Wait_Set and cancel through the
// system calls, against the host machine (M02-1 §7).
#include <kbase/binding.h>
#include <kbase/counter.h>
#include <kbase/klogring.h>
#include <kbase/signal.h>
#include <kbase/syscall.h>
#include <kbase/waitset.h>
#include <rt/test.h>

#include "host/kbase/machine.inc"

#define MIB (UINT64_C(1) << 20)
#define MS UINT64_C(1000000)
#define LOW 5
#define HIGH 6
#define MANY 200

static struct domain *first;
static struct thread *boss; // runs whenever nothing above it can
static uint64_t own_domain, page;

static void settle(void)
{
    for (int i = 0; i < 100000 && object_work(8, 1); i++) {
    }
}

static struct thread *spawn(struct domain *d, unsigned priority)
{
    struct sched *s;
    struct thread *t;
    CHECK(sched_new(d->account, VX_SCHED_TIMESHARE, priority, 100000, 0, 0, &s) == VX_OK);
    CHECK(thread_new(d, s, USER_BASE, USER_BASE + MIB, 0, 0, &t) == VX_OK);
    object_drop(&s->object);
    return t;
}

// Makes the current thread's call; a rewound one runs again until it blocks or
// ends. The status, or WAIT_BLOCKED.
static uint32_t sys(uint64_t number, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                    uint64_t a4)
{
    struct thread *t = sched_current();
    uint64_t in[7] = {number, a0, a1, a2, a3, a4, 0};
    memcpy(t->regs.r, in, sizeof in);
    t->regs.r[7] = 999;
    t->regs.r[12] = 0;
    for (int i = 0; i < 100000; i++) {
        uint64_t before = t->regs.r[12];
        syscall();
        if (atomic_load(&t->state) == THREAD_BLOCKED)
            return WAIT_BLOCKED;
        if (t->regs.r[12] == before)
            break;
    }
    return (uint32_t)t->regs.r[7];
}

#define SYS5(op, a, b, c, d, e, ...) sys(VX_OP_##op, a, b, c, d, e)
#define CALL(op, ...) SYS5(op, __VA_ARGS__, 0, 0, 0, 0, 0)
#define RESULT (sched_current()->regs.r[8])

static void boot(void)
{
    host_boot();
    account_reset();
    object_reset();
    space_reset();
    memory_register();
    domain_register();
    thread_register();
    waitset_reset();
    sync_register();
    sched_init(1);
    host_core = 0;
    host_now = MS;
    CHECK(domain_first(48 * MIB, &first) == VX_OK);
    boss = spawn(first, LOW);
    CHECK(sched_start(boss) && sched_next() == boss);
    CHECK(object_hold(&first->object));
    CHECK(handle_install(&first->handles, &first->object,
                         VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_MAP |
                             VX_R_DOMAIN_SPAWN,
                         &own_domain) == VX_OK);
    CHECK(CALL(mem_create, 0, 0, 4) == VX_OK);
    uint64_t memory = RESULT;
    CHECK(CALL(map, own_domain, memory, 0, 4 * PAGE_SIZE, 0) == VX_INVALID); // no access
    struct thread *t = boss;
    uint64_t in[7] = {
        VX_OP_map, own_domain, memory, 0, 4 * PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE};
    memcpy(t->regs.r, in, sizeof in);
    syscall();
    CHECK(t->regs.r[7] == VX_OK);
    page = RESULT;
}

// A thread above the boss, running: it makes the next call.
static struct thread *enter(struct domain *d)
{
    struct thread *t = spawn(d, HIGH);
    CHECK(sched_start(t) && sched_next() == t);
    return t;
}

// The current thread has blocked: back to whoever is next.
static void leave(struct thread *t)
{
    CHECK(atomic_load(&t->state) == THREAD_BLOCKED);
    CHECK(sched_next() != t);
}

// Runs t, which has been woken, and completes a rewound call.
static uint32_t resume(struct thread *t)
{
    CHECK(sched_next() == t);
    if (t->op.waiting) {
        syscall();
        if (atomic_load(&t->state) == THREAD_BLOCKED)
            return WAIT_BLOCKED;
    }
    return (uint32_t)t->regs.r[7];
}

static void finish(struct thread *t)
{
    if (atomic_load(&t->state) != THREAD_EXITED) {
        thread_kill(t);
        sched_next();
    }
    CHECK(atomic_load(&t->state) == THREAD_EXITED);
    object_drop(&t->object);
}

static bool blocked(struct thread *t)
{
    return atomic_load(&t->state) == THREAD_BLOCKED;
}

static uint32_t status_of(struct thread *t)
{
    return (uint32_t)t->regs.r[7];
}

static struct object *object_of(uint64_t handle)
{
    PINNED p = {0};
    CHECK(handle_get(&first->handles, handle, UINT32_MAX, &p) == VX_OK);
    return p.object;
}

static uint64_t new_signal(void)
{
    CHECK(CALL(signal_create, 0) == VX_OK);
    return RESULT;
}

static uint64_t weaker(uint64_t handle, uint64_t rights)
{
    CHECK(CALL(copy, handle, rights) == VX_OK);
    return RESULT;
}

// ---- the deadline heap ----

static void test_heap(void)
{
    static struct timer timer[2000];
    struct timer *root = nullptr;
    uint64_t seed = 12345;
    for (int i = 0; i < 2000; i++) {
        seed = seed * 6364136223846793005u + 1;
        timer[i].latest = seed % 500; // many equal keys
        timer_heap_insert(&root, &timer[i]);
    }
    for (int i = 0; i < 2000; i += 3)
        timer_heap_remove(&root, &timer[i]);
    uint64_t last = 0;
    int left = 0;
    for (struct timer *t; (t = timer_heap_first(root)); left++) {
        CHECK(t->latest >= last);
        last = t->latest;
        timer_heap_remove(&root, t);
    }
    CHECK(left == 2000 - 667);
}

// Waits with mixed leeways: the timer is set to the earliest latest, and every
// deadline passed by then is taken with it.
static void test_leeway(void)
{
    boot();
    uint64_t s = new_signal();
    struct thread *a = enter(first);
    CHECK(CALL(signal_wait, s, 1, 10 * MS, 5 * MS) == WAIT_BLOCKED);
    leave(a);
    struct thread *b = enter(first);
    CHECK(CALL(signal_wait, s, 1, 12 * MS, 0) == WAIT_BLOCKED);
    leave(b);
    host_now = 9 * MS;
    sched_timer();
    CHECK(blocked(a) && blocked(b));
    sched_next();
    CHECK(host_timer[0] <= 12 * MS);
    host_now = 12 * MS;
    sched_timer();
    CHECK(!blocked(a) && !blocked(b));
    CHECK(status_of(a) == VX_TIMED_OUT && status_of(b) == VX_TIMED_OUT);
    finish(a);
    finish(b);
}

// ---- Signal ----

static void test_signal(void)
{
    boot();
    uint64_t s = new_signal();
    CHECK(CALL(signal_raise, s, 6) == VX_OK);
    CHECK(CALL(signal_wait, s, 0) == VX_INVALID);
    CHECK(CALL(signal_wait, s, 2) == VX_OK && RESULT == 2);
    CHECK(CALL(signal_wait, s, 2, 1) == VX_WOULD_BLOCK);
    CHECK(CALL(signal_wait, s, 2, MS) == VX_TIMED_OUT);
    CHECK(CALL(signal_wait, s, 7) == VX_OK && RESULT == 4);
    CHECK(CALL(signal_raise, 999, 1) == VX_BAD_HANDLE);
    CHECK(CALL(signal_wait, own_domain, 1) == VX_BAD_HANDLE);
    CHECK(CALL(signal_raise, weaker(s, VX_R_SIGNAL_WAIT), 1) == VX_NO_RIGHTS);
    CHECK(CALL(signal_wait, weaker(s, VX_R_SIGNAL_RAISE), 1) == VX_NO_RIGHTS);

    // Woken by a raise with the bits it wanted; the rest stay.
    struct thread *a = enter(first);
    CHECK(CALL(signal_wait, s, 5) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(signal_raise, s, 2) == VX_OK);
    CHECK(blocked(a));
    CHECK(CALL(thread_self, 0) == VX_OK);
    CHECK(CALL(signal_raise, s, 9) == VX_OK);
    CHECK(!blocked(a));
    CHECK(resume(a) == VX_OK && a->regs.r[8] == 1 && a->regs.r[12] == 0);
    CHECK(sys(VX_OP_signal_wait, s, 10, 1, 0, 0) == VX_WOULD_BLOCK ||
          sched_current()->regs.r[8] == 10);

    // Timed out: no bits are taken.
    CHECK(CALL(signal_wait, s, 16, host_now + MS) == WAIT_BLOCKED);
    leave(a);
    host_now += MS;
    sched_timer();
    CHECK(status_of(a) == VX_TIMED_OUT && a->regs.r[8] == 0);
    CHECK(resume(a) == VX_TIMED_OUT);
    CHECK(CALL(signal_raise, s, 16) == VX_OK);
    CHECK(CALL(signal_wait, s, 16, 1) == VX_OK && RESULT == 16);

    // Killed while blocked: ended at once, off the signal.
    CHECK(CALL(signal_wait, s, 32) == WAIT_BLOCKED);
    leave(a);
    struct signal *signal = (struct signal *)object_of(s);
    thread_kill(a);
    CHECK(atomic_load(&a->state) == THREAD_EXITED && list_empty(&signal->raise.waiters));
    object_drop(&a->object);
    CHECK(CALL(signal_raise, s, 32) == VX_OK);
    CHECK(CALL(signal_wait, s, 32, 1) == VX_OK && RESULT == 32);

    // The last handle goes under a waiter.
    a = enter(first);
    CHECK(CALL(signal_wait, s, 64) == WAIT_BLOCKED);
    leave(a);
    CHECK(handle_close_all(&first->handles, 0) == false);
    settle();
}

static void test_signal_ended(void)
{
    boot();
    uint64_t s = new_signal();
    struct thread *a = enter(first);
    CHECK(CALL(signal_wait, s, 1) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(close, s) == VX_OK);
    CHECK(CALL(signal_wait, s, 1) == VX_BAD_HANDLE);
    settle(); // the destructor wakes it
    CHECK(status_of(a) == VX_REVOKED);
    finish(a);

    s = new_signal();
    object_end(object_of(s));
    CHECK(CALL(signal_raise, s, 1) == VX_REVOKED);
    CHECK(CALL(signal_wait, s, 1) == VX_REVOKED);
    CHECK(CALL(close, s) == VX_OK);
    settle();
}

// More waiters than one step: the walk goes on from the notify queue.
static void test_many_waiters(void)
{
    boot();
    uint64_t s = new_signal(), other = new_signal();
    struct signal *signal = (struct signal *)object_of(s);
    static struct thread *t[50];
    for (int i = 0; i < 50; i++) {
        t[i] = enter(first);
        CHECK(CALL(signal_wait, s, UINT64_C(1) << i) == WAIT_BLOCKED);
        leave(t[i]);
    }
    signal_raise(signal, (UINT64_C(1) << 50) - 1 - (UINT64_C(1) << 3));
    CHECK(!blocked(t[0]) && !blocked(t[31]) && blocked(t[32]) && blocked(t[49]));
    CHECK(signal->raise.walking);
    signal_raise(signal, UINT64_C(1) << 3); // behind the cursor: one more pass
    CHECK(blocked(t[3]) && signal->raise.again);
    settle();
    for (int i = 0; i < 50; i++)
        CHECK(!blocked(t[i]) && t[i]->regs.r[8] == UINT64_C(1) << i);
    CHECK(!signal->raise.walking && !signal->raise.bits);
    for (int i = 0; i < 50; i++)
        finish(t[i]);

    // Closed with a walk pending: the rest are told.
    for (int i = 0; i < 50; i++) {
        t[i] = enter(first);
        CHECK(CALL(signal_wait, s, i < 40 ? 1 : 2) == WAIT_BLOCKED);
        leave(t[i]);
    }
    signal_raise(signal, 2);
    CHECK(signal->raise.walking);
    CHECK(CALL(close, s) == VX_OK);
    settle();
    for (int i = 0; i < 50; i++) {
        CHECK(!blocked(t[i]));
        CHECK(status_of(t[i]) == VX_REVOKED || status_of(t[i]) == VX_OK);
        finish(t[i]);
    }
    CHECK(CALL(close, other) == VX_OK);
}

// ---- cancel ----

static void test_cancel(void)
{
    boot();
    uint64_t s = new_signal();
    struct thread *a = enter(first);
    CHECK(CALL(signal_wait, s, 1) == WAIT_BLOCKED);
    leave(a);
    CHECK(object_hold(&a->object));
    uint64_t h;
    CHECK(handle_install(&first->handles, &a->object, VX_R_MANAGE | VX_R_INSPECT, &h) == VX_OK);
    CHECK(CALL(thread_info, h) == VX_OK && RESULT == VX_THREAD_BLOCKED);
    CHECK(CALL(thread_cancel, h, 2) == VX_INVALID);
    CHECK(CALL(thread_cancel, weaker(s, 0), 0) == VX_BAD_HANDLE);
    CHECK(CALL(thread_cancel, 999, 0) == VX_BAD_HANDLE);
    CHECK(CALL(thread_cancel, h, 0) == VX_OK);
    CHECK(!blocked(a) && status_of(a) == VX_CANCELED);
    CHECK(resume(a) == VX_CANCELED && !atomic_load(&a->cancel));
    // Once: the next wait sleeps.
    CHECK(CALL(signal_wait, s, 1) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(signal_raise, s, 1) == VX_OK);
    CHECK(resume(a) == VX_OK);
    // A mark set while running: a poll leaves it, the next wait takes it.
    thread_cancel(a, false);
    CHECK(CALL(signal_wait, s, 1, 1) == VX_WOULD_BLOCK);
    CHECK(CALL(signal_wait, s, 1) == VX_CANCELED);
    CHECK(CALL(signal_wait, s, 1, 1) == VX_WOULD_BLOCK);
    thread_cancel(a, false);
    CHECK(CALL(thread_cancel, h, 1) == VX_OK);
    CHECK(CALL(signal_wait, s, 1) == WAIT_BLOCKED);
    leave(a);
    uint64_t weak = weaker(s, 0);
    CHECK(CALL(close, weak) == VX_OK);
    finish(a);
}

static void test_cancel_rights(void)
{
    boot();
    struct thread *a = spawn(first, LOW);
    CHECK(object_hold(&a->object));
    uint64_t h;
    CHECK(handle_install(&first->handles, &a->object, VX_R_INSPECT, &h) == VX_OK);
    CHECK(CALL(thread_cancel, h, 0) == VX_NO_RIGHTS);
    object_end(&a->object);
    CHECK(CALL(thread_cancel, h, 0) == VX_REVOKED);
}

// ---- Doorbell ----

static void test_doorbell(void)
{
    boot();
    uint64_t s = new_signal();
    CHECK(CALL(doorbell_create, s, 0, 2) == VX_INVALID);
    CHECK(CALL(doorbell_create, s, 3, 2) == VX_INVALID);
    CHECK(CALL(doorbell_create, weaker(s, VX_R_SIGNAL_RAISE), 1, 2) == VX_NO_RIGHTS);
    CHECK(CALL(doorbell_create, own_domain, 1, 2) == VX_BAD_HANDLE);
    CHECK(CALL(doorbell_create, s, 1, 2) == VX_OK);
    uint64_t bell = RESULT;
    CHECK(CALL(doorbell_ring, s) == VX_BAD_HANDLE);
    CHECK(CALL(doorbell_ring, weaker(bell, VX_R_INSPECT)) == VX_NO_RIGHTS);
    CHECK(CALL(doorbell_ring, bell) == VX_OK);
    CHECK(CALL(signal_wait, s, 3, 1) == VX_OK && RESULT == 1);

    struct thread *a = enter(first);
    CHECK(CALL(signal_wait, s, 2) == WAIT_BLOCKED);
    leave(a);
    uint64_t second = weaker(bell, VX_R_DOORBELL_RING | VX_R_GRANT);
    CHECK(CALL(close, bell) == VX_OK);
    // The weaker copy made above for the rights test still holds it too.
    CHECK(CALL(close, second) == VX_OK);
    settle();
    CHECK(blocked(a));
    finish(a);

    CHECK(CALL(doorbell_create, s, 1, 2) == VX_OK);
    bell = RESULT;
    a = enter(first);
    CHECK(CALL(signal_wait, s, 2) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(close, bell) == VX_OK);
    settle();
    CHECK(!blocked(a) && a->regs.r[8] == 2);
    finish(a);

    CHECK(CALL(doorbell_create, s, 1, 2) == VX_OK);
    object_end(object_of(RESULT));
    CHECK(CALL(doorbell_ring, RESULT) == VX_REVOKED);
    settle();
}

// A doorbell's maker dies: its peer hears.
static void test_doorbell_death(void)
{
    boot();
    uint64_t s = new_signal();
    struct domain *d;
    CHECK(domain_new(first, 0, HIGH, MIB, &d) == VX_OK);
    struct doorbell *bell;
    CHECK(doorbell_new(d->account, (struct signal *)object_of(s), 1, 4, &bell) == VX_OK);
    uint64_t h;
    CHECK(handle_install(&d->handles, &bell->object, VX_R_DOORBELL_RING, &h) == VX_OK);
    domain_kill(d, VX_CAUSE_KILLED, 0);
    settle();
    CHECK(CALL(signal_wait, s, 4, 1) == VX_OK && RESULT == 4);
    object_drop(&d->object);
}

// ---- out of handles, budget and frames ----

static uint32_t create(unsigned which, uint64_t signal)
{
    return which == 3   ? CALL(counter_create, 0)
           : which == 0 ? CALL(signal_create, 0)
           : which == 1 ? CALL(waitset_create, 0)
                        : CALL(doorbell_create, signal, 1, 2);
}

static void test_short(void)
{
    for (unsigned which = 0; which < 4; which++) {
        boot();
        uint64_t s = new_signal();
        static uint32_t slots[VX_HANDLES_MAX];
        unsigned taken = 0;
        while (handle_reserve(&first->handles, 1, &slots[taken]) == VX_OK)
            taken++;
        CHECK(create(which, s) == VX_LIMIT);
        handle_unreserve(&first->handles, taken, slots);
        uint64_t left = account_limit(first->account) - account_used(first->account);
        CHECK(account_charge(first->account, left) == VX_OK);
        CHECK(create(which, s) == VX_BUDGET);
        account_uncharge(first->account, left);
        CHECK(CALL(signal_wait, s, 2, 1) == VX_WOULD_BLOCK); // no bell failed loudly
    }
    // No frame for a kind's first object.
    boot();
    while (frame_alloc(0)) {
    }
    CHECK(create(0, 0) == VX_NO_MEMORY);
    CHECK(create(1, 0) == VX_NO_MEMORY);
    CHECK(create(3, 0) == VX_NO_MEMORY);
    boot();
    uint64_t s = new_signal();
    while (frame_alloc(0)) {
    }
    CHECK(create(2, s) == VX_NO_MEMORY);
}

// ---- address wait ----

static void poke(uint64_t va, uint32_t value)
{
    CHECK(space_copy_out(&first->space, va, &value, sizeof value) == VX_OK);
}

static uint32_t wake_all(uint64_t va, uint64_t count, uint64_t *woken)
{
    uint32_t status = CALL(addr_wake, va, count);
    *woken = RESULT;
    return status;
}

static void test_addr(void)
{
    boot();
    uint64_t woken;
    CHECK(CALL(addr_wait, page + 2, 0) == VX_INVALID);
    CHECK(CALL(addr_wait, page, UINT64_C(1) << 32) == VX_INVALID);
    CHECK(CALL(addr_wait, page, 0, 0, 0, sched_current()->id) == VX_INVALID);
    CHECK(CALL(addr_wait, 0x1000, 0) == VX_INVALID);
    CHECK(CALL(addr_wait, page + 64 * PAGE_SIZE, 0) == VX_INVALID);
    CHECK(CALL(addr_wake, page + 2, 1) == VX_INVALID);
    CHECK(CALL(addr_wake, 0x1000, 1) == VX_INVALID);
    CHECK(CALL(addr_wait, page, 7) == VX_WOULD_BLOCK);
    CHECK(CALL(addr_wait, page, 0, 1) == VX_WOULD_BLOCK);
    CHECK(CALL(addr_wait, page, 0, MS) == VX_TIMED_OUT);
    CHECK(wake_all(page, 10, &woken) == VX_OK && woken == 0);

    // A thread's id can be guessed while it is still being made: its donation
    // state is not in place yet, and nothing is donated to it.
    struct object *half;
    CHECK(object_new(VX_KIND_THREAD, first->account, &half) == VX_OK);
    ((struct thread *)half)->domain = first;
    struct thread *w = enter(first);
    CHECK(CALL(addr_wait, page, 0, 0, 0,
               (uint64_t)life_generation(&half->life) << 32 | half->index) == WAIT_BLOCKED);
    CHECK(!atomic_load(&w->blocked_on));
    leave(w);
    thread_cancel(w, false);
    finish(w);
    object_end_unpublished(half);

    // An owner that is no thread of ours is no error.
    struct thread *a = enter(first);
    CHECK(CALL(addr_wait, page, 0, 0, 0, 999999) == WAIT_BLOCKED);
    leave(a);
    struct thread *b = enter(first);
    CHECK(CALL(addr_wait, page, 0, host_now + MS) == WAIT_BLOCKED);
    leave(b);
    struct thread *c = enter(first);
    CHECK(CALL(addr_wait, page + 4, 0) == WAIT_BLOCKED);
    leave(c);
    CHECK(wake_all(page, 1, &woken) == VX_OK && woken == 1);
    CHECK(!blocked(a) && blocked(b) && blocked(c) && status_of(a) == VX_OK);
    host_now += MS;
    sched_timer();
    CHECK(status_of(b) == VX_TIMED_OUT && blocked(c));
    thread_cancel(c, false);
    CHECK(status_of(c) == VX_CANCELED);
    finish(a);
    finish(b);
    finish(c);

    // Read-only, and uncached, memory are no place to wait.
    CHECK(CALL(mem_create, 0, 0, 1) == VX_OK);
    uint64_t va;
    CHECK(space_map(&first->space, (struct memory *)object_of(RESULT), 0, 1, 0, VX_MAP_READ,
                    VX_MAP_READ, &va) == VX_OK);
    CHECK(CALL(addr_wait, va, 0) == VX_INVALID);

    // A page that has to be filled, with no budget and then no frame.
    uint64_t left = account_limit(first->account) - account_used(first->account);
    CHECK(account_charge(first->account, left) == VX_OK);
    CHECK(CALL(addr_wait, page + 3 * PAGE_SIZE, 0) == VX_BUDGET);
    account_uncharge(first->account, left);
    while (frame_alloc(0)) {
    }
    CHECK(CALL(addr_wait, page + 3 * PAGE_SIZE, 0) == VX_NO_MEMORY);
}

// Many waiters on several words; a wake in steps passes over later arrivals.
static void test_addr_many(void)
{
    boot();
    poke(page, 0);
    static struct thread *t[MANY], *late;
    for (int i = 0; i < MANY; i++) {
        t[i] = enter(first);
        CHECK(CALL(addr_wait, page + (i % 2) * 8, 0) == WAIT_BLOCKED);
        leave(t[i]);
    }
    // The wake's first step, by hand, then an arrival, then the rest.
    struct thread *w = enter(first);
    uint64_t in[7] = {VX_OP_addr_wake, page, UINT64_MAX};
    memcpy(w->regs.r, in, sizeof in);
    w->regs.r[12] = 0;
    syscall();
    CHECK(w->regs.r[12] == 1 && w->op.walk.walking);
    late = spawn(first, HIGH + 1);
    CHECK(sched_start(late) && sched_next() == late);
    CHECK(CALL(addr_wait, page, 0) == WAIT_BLOCKED);
    leave(late);
    while (w->regs.r[12]) {
        uint64_t before = w->regs.r[12];
        syscall();
        if (w->regs.r[12] == before)
            break;
    }
    CHECK(status_of(w) == VX_OK && w->regs.r[8] == MANY / 2 && !w->op.number);
    for (int i = 0; i < MANY; i++)
        CHECK(blocked(t[i]) == (i % 2 == 1));
    CHECK(blocked(late));
    finish(w);

    // A waker killed half way takes its cursor with it.
    for (int i = 0; i < MANY; i += 2)
        finish(t[i]); // all the woken ones: they are ready above the boss
    for (int i = 0; i < MANY; i += 2) {
        t[i] = enter(first);
        CHECK(CALL(addr_wait, page + 8, 0) == WAIT_BLOCKED);
        leave(t[i]);
    }
    w = enter(first);
    in[1] = page + 8;
    memcpy(w->regs.r, in, sizeof in);
    w->regs.r[12] = 0;
    syscall();
    CHECK(w->op.walk.walking);
    finish(w);
    int still = 0;
    for (int i = 0; i < MANY; i++)
        still += blocked(t[i]);
    CHECK(still == MANY - 64 && !w->op.walk.walking);

    // thread_exit clears its word and wakes all who wait on it.
    poke(page + 8, 0);
    for (int i = 0; i < MANY; i++) {
        if (!blocked(t[i])) {
            finish(t[i]);
            t[i] = nullptr;
        }
    }
    struct thread *e = enter(first);
    CHECK(CALL(thread_exit, 0, page + 8) != WAIT_BLOCKED);
    CHECK(sched_next() != e && atomic_load(&e->state) == THREAD_EXITED);
    for (int i = 0; i < MANY; i++)
        CHECK(!t[i] || !blocked(t[i]));
    object_drop(&e->object);
    for (int i = 0; i < MANY; i++) {
        if (t[i])
            finish(t[i]);
    }
    finish(late);
}

// ---- Wait_Set ----

static uint64_t new_set(void)
{
    CHECK(CALL(waitset_create, 0) == VX_OK);
    return RESULT;
}

static struct vx_event event_at(unsigned i)
{
    struct vx_event e;
    CHECK(space_copy_in(&first->space, &e, page + 256 + i * sizeof e, sizeof e) == VX_OK);
    return e;
}

#define EVENTS (page + 256)

static void test_waitset(void)
{
    boot();
    uint64_t set = new_set(), s = new_signal(), r = new_signal();
    CHECK(CALL(waitset_wait, set, EVENTS, 0) == VX_INVALID);
    CHECK(CALL(waitset_wait, set, EVENTS, 9) == VX_INVALID);
    CHECK(CALL(waitset_wait, set, EVENTS + 4, 1) == VX_INVALID);
    CHECK(CALL(waitset_wait, set, 0x1000, 1) == VX_INVALID);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, MS) == VX_TIMED_OUT);
    CHECK(CALL(waitset_wait, s, EVENTS, 8) == VX_BAD_HANDLE);
    CHECK(CALL(waitset_wait, weaker(s, 0), EVENTS, 8) == VX_BAD_HANDLE);

    CHECK(CALL(waitset_watch, set, s, 1, 10, 5) == VX_INVALID); // a counter's
    CHECK(CALL(waitset_watch, set, 0, 1, 10) == VX_INVALID);
    CHECK(CALL(waitset_watch, set, set, 1) == VX_BAD_HANDLE);
    CHECK(CALL(waitset_watch, s, s, 1) == VX_BAD_HANDLE);
    CHECK(CALL(waitset_watch, set, 999, 1) == VX_BAD_HANDLE);
    CHECK(CALL(waitset_watch, set, weaker(s, VX_R_SIGNAL_RAISE), 1) == VX_NO_RIGHTS);
    CHECK(CALL(waitset_watch, set, own_domain, 1) == VX_OK); // a domain, while it lives
    CHECK(CALL(waitset_watch, set, own_domain, 0) == VX_OK);

    // Levels: reported while they hold, consuming nothing.
    CHECK(CALL(signal_raise, s, 6) == VX_OK);
    CHECK(CALL(waitset_watch, set, s, 2, 10) == VX_OK);
    CHECK(CALL(waitset_watch, set, r, 1, 11) == VX_OK);
    for (int i = 0; i < 2; i++) {
        CHECK(CALL(waitset_wait, set, EVENTS, 8) == VX_OK && RESULT == 1);
        CHECK(event_at(0).cookie == 10 && event_at(0).bits == 2 &&
              event_at(0).kind == VX_KIND_SIGNAL);
    }
    CHECK(CALL(signal_wait, s, 2) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);
    CHECK(CALL(waitset_watch, set, s, 4, 12) == VX_OK); // replaced
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == VX_OK && RESULT == 1 && event_at(0).cookie == 12);
    // More ready than asked for: they take turns.
    CHECK(CALL(signal_raise, r, 1) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 1) == VX_OK && event_at(0).cookie == 11);
    CHECK(CALL(waitset_wait, set, EVENTS, 1) == VX_OK && event_at(0).cookie == 12);
    CHECK(CALL(waitset_watch, set, s, 0) == VX_OK);
    CHECK(CALL(waitset_watch, set, s, 0) == VX_OK);
    CHECK(CALL(signal_wait, r, 1) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);

    // Blocked, then woken by a source: the call runs again and collects.
    struct thread *a = enter(first);
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == VX_BUSY);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);
    CHECK(CALL(signal_raise, r, 1) == VX_OK);
    CHECK(!blocked(a) && a->regs.r[12] == 1);
    CHECK(resume(a) == VX_OK && a->regs.r[8] == 1 && !a->op.number);
    CHECK(CALL(signal_wait, r, 1) == VX_OK);

    // Woken, but the level has gone before it ran: it sleeps again, to the same
    // deadline.
    CHECK(CALL(waitset_wait, set, EVENTS, 8, host_now + MS) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(signal_raise, r, 1) == VX_OK);
    CHECK(CALL(signal_wait, r, 1) == VX_OK);
    CHECK(resume(a) == WAIT_BLOCKED);
    leave(a);
    // Timed out and canceled: it takes no event.
    host_now += MS;
    sched_timer();
    CHECK(resume(a) == VX_TIMED_OUT && !a->op.number);
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == WAIT_BLOCKED);
    leave(a);
    thread_cancel(a, false);
    CHECK(resume(a) == VX_CANCELED && !atomic_load(&a->cancel));

    // By cookie, every one with it.
    CHECK(CALL(waitset_watch, set, s, 1, 20) == VX_OK);
    CHECK(CALL(waitset_watch, set, r, 1, 20) == VX_OK);
    CHECK(CALL(signal_raise, s, 1) == VX_OK);
    CHECK(CALL(waitset_watch, set, 0, 0, 20) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);
    CHECK(((struct signal *)object_of(s))->watchers.count == 0);

    // A source that ends is reported once, gone, and forgotten.
    CHECK(CALL(waitset_watch, set, r, 8, 30) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(close, r) == VX_OK);
    settle();
    CHECK(resume(a) == VX_OK && a->regs.r[8] == 1);
    CHECK(event_at(0).cookie == 30 && event_at(0).kind == (VX_KIND_SIGNAL | VX_EVENT_GONE));
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);

    // The set itself goes under its waiter.
    CHECK(CALL(waitset_watch, set, s, 8, 31) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == WAIT_BLOCKED);
    leave(a);
    struct signal *signal = (struct signal *)object_of(s);
    CHECK(CALL(close, set) == VX_OK);
    settle();
    CHECK(resume(a) == VX_REVOKED && !signal->watchers.count);
    finish(a);
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == VX_BAD_HANDLE);
}

// A thread as a source, and the two bounds.
static void test_waitset_bounds(void)
{
    boot();
    uint64_t set = new_set();
    struct thread *t = spawn(first, LOW - 1);
    CHECK(object_hold(&t->object));
    uint64_t h;
    CHECK(handle_install(&first->handles, &t->object, VX_R_INSPECT | VX_R_MANAGE, &h) == VX_OK);
    CHECK(CALL(waitset_watch, set, h, 1, 40) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);
    thread_kill(t);
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == VX_OK && event_at(0).cookie == 40 &&
          event_at(0).bits == 1 && event_at(0).kind == VX_KIND_THREAD);
    CHECK(CALL(close, h) == VX_OK);
    object_drop(&t->object);
    settle();
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == VX_OK &&
          event_at(0).kind == (VX_KIND_THREAD | VX_EVENT_GONE));

    static uint64_t signal[VX_SOURCES_PER_SET + 1];
    for (int i = 0; i <= VX_SOURCES_PER_SET; i++)
        signal[i] = new_signal();
    for (int i = 0; i < VX_SOURCES_PER_SET; i++)
        CHECK(CALL(waitset_watch, set, signal[i], 1, 1) == VX_OK);
    CHECK(CALL(waitset_watch, set, signal[VX_SOURCES_PER_SET], 1, 1) == VX_LIMIT);
    CHECK(CALL(waitset_watch, set, signal[0], 2, 1) == VX_OK); // replacing is not adding
    uint64_t sets[VX_SETS_PER_SOURCE];
    for (int i = 0; i < VX_SETS_PER_SOURCE; i++) {
        sets[i] = new_set();
        CHECK(CALL(waitset_watch, sets[i], signal[VX_SOURCES_PER_SET], 1) == VX_OK);
    }
    uint64_t ninth = new_set();
    CHECK(CALL(waitset_watch, ninth, signal[VX_SOURCES_PER_SET], 1) == VX_LIMIT);

    uint64_t left = account_limit(first->account) - account_used(first->account);
    CHECK(account_charge(first->account, left) == VX_OK);
    CHECK(CALL(waitset_watch, ninth, signal[1], 1) == VX_BUDGET);
    CHECK(CALL(waitset_watch, sets[0], signal[VX_SOURCES_PER_SET], 2) == VX_OK);
    account_uncharge(first->account, left);

    object_end(object_of(ninth));
    CHECK(CALL(waitset_watch, ninth, signal[1], 1) == VX_REVOKED);
    object_end(object_of(signal[2]));
    CHECK(CALL(waitset_watch, set, signal[2], 1) == VX_REVOKED);
    for (int i = 0; i < VX_SETS_PER_SOURCE; i++)
        CHECK(CALL(close, sets[i]) == VX_OK);
    CHECK(CALL(close, set) == VX_OK);
    settle();
    CHECK(!((struct signal *)object_of(signal[0]))->watchers.count);
    CHECK(!((struct signal *)object_of(signal[VX_SOURCES_PER_SET]))->watchers.count);
}

static void test_waitset_memory(void)
{
    boot();
    uint64_t set = new_set(), s = new_signal();
    while (frame_alloc(0)) {
    }
    // No record has been made yet, so the first needs a frame.
    CHECK(CALL(waitset_watch, set, s, 1) == VX_NO_MEMORY);
}

// ---- Counter ----

#define SECOND (sched_current()->regs.r[9])

static uint64_t new_counter(uint64_t value)
{
    CHECK(CALL(counter_create, value) == VX_OK);
    return RESULT;
}

static uint64_t page_word(uint64_t at)
{
    uint64_t v = 0;
    CHECK(space_copy_in(&first->space, &v, at, sizeof v) == VX_OK);
    return v;
}

static void test_counter(void)
{
    boot();
    uint64_t c = new_counter(5), s = new_signal();
    CHECK(CALL(counter_wait, c, 5) == VX_OK && RESULT == 5 && SECOND == VX_COUNTER_NONE);
    CHECK(CALL(counter_wait, c, 6, 1) == VX_WOULD_BLOCK);
    CHECK(CALL(counter_wait, c, 6, MS) == VX_TIMED_OUT);
    CHECK(CALL(counter_signal, c, 4, 0) == VX_BUSY);
    CHECK(CALL(counter_signal, c, 6, 4) == VX_INVALID);
    CHECK(CALL(counter_signal, 999, 6, 0) == VX_BAD_HANDLE);
    CHECK(CALL(counter_signal, s, 6, 0) == VX_BAD_HANDLE);
    CHECK(CALL(counter_wait, s, 0) == VX_BAD_HANDLE);
    CHECK(CALL(counter_page, s) == VX_BAD_HANDLE);
    uint64_t waiter = weaker(c, VX_R_COUNTER_WAIT);
    CHECK(CALL(counter_signal, waiter, 6, 0) == VX_NO_RIGHTS);
    uint64_t no_wait = weaker(c, VX_R_COUNTER_SIGNAL);
    CHECK(CALL(counter_wait, no_wait, 0) == VX_NO_RIGHTS);
    CHECK(CALL(counter_page, no_wait) == VX_NO_RIGHTS);
    CHECK(CALL(close, no_wait) == VX_OK);

    // The page: read only, and what the signals say.
    CHECK(CALL(counter_page, waiter) == VX_OK);
    uint64_t handle = RESULT, at;
    {
        PINNED p = {0};
        CHECK(handle_get(&first->handles, handle, 1u << VX_KIND_MEMORY, &p) == VX_OK);
        CHECK(p.rights == (VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ));
        CHECK(space_map(&first->space, (struct memory *)p.object, 0, 1, 0, VX_MAP_READ, VX_MAP_READ,
                        &at) == VX_OK);
    }
    CHECK(page_word(at) == 5 && page_word(at + 8) == 0);

    // A waiter is woken once its threshold is reached, not before.
    struct thread *a = enter(first);
    CHECK(CALL(counter_wait, c, 10) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(counter_signal, c, 8, 0) == VX_OK && blocked(a));
    CHECK(CALL(counter_signal, c, 11, 0) == VX_OK && !blocked(a));
    CHECK(resume(a) == VX_OK && a->regs.r[8] == 11 && a->regs.r[9] == 0);
    CHECK(page_word(at) == 11);

    CHECK(CALL(counter_wait, c, 100, host_now + MS) == WAIT_BLOCKED);
    leave(a);
    host_now += MS;
    sched_timer();
    CHECK(resume(a) == VX_TIMED_OUT && a->regs.r[8] == 0);
    CHECK(CALL(counter_wait, c, 100) == WAIT_BLOCKED);
    leave(a);
    thread_cancel(a, false);
    CHECK(resume(a) == VX_CANCELED);

    // A status wakes every threshold, is set once, and stays.
    CHECK(CALL(counter_wait, c, 100) == WAIT_BLOCKED);
    leave(a);
    struct thread *b = enter(first);
    CHECK(CALL(counter_wait, c, UINT64_MAX) == WAIT_BLOCKED);
    leave(b);
    CHECK(CALL(counter_signal, c, 12, VX_COUNTER_ERROR) == VX_OK);
    CHECK(!blocked(a) && !blocked(b) && b->regs.r[8] == 12 && b->regs.r[9] == VX_COUNTER_ERROR);
    CHECK(page_word(at) == 12 && page_word(at + 8) == VX_COUNTER_ERROR);
    finish(a);
    finish(b);
    CHECK(CALL(counter_signal, c, 13, VX_COUNTER_OK) == VX_BUSY);
    CHECK(CALL(counter_signal, c, 13, 0) == VX_OK);
    CHECK(CALL(counter_wait, c, 500) == VX_OK && RESULT == 13 && SECOND == VX_COUNTER_ERROR);
    CHECK(CALL(close, c) == VX_OK);
    CHECK(page_word(at + 8) == VX_COUNTER_ERROR); // not overwritten by gone

    object_end(object_of(waiter));
    CHECK(CALL(counter_signal, waiter, 20, 0) == VX_REVOKED);
    CHECK(CALL(counter_wait, waiter, 0) == VX_REVOKED);
    CHECK(CALL(counter_page, waiter) == VX_REVOKED);
    CHECK(CALL(close, waiter) == VX_OK);
    settle();
}

// The last handle with SIGNAL going, closed or attenuated away, is `gone`; the
// last handle at all going revokes the waits.
static void test_counter_gone(void)
{
    boot();
    for (unsigned attenuated = 0; attenuated < 2; attenuated++) {
        uint64_t c = new_counter(0);
        uint64_t waiter = weaker(c, VX_R_COUNTER_WAIT | VX_R_GRANT);
        uint64_t second = weaker(c, VX_R_COUNTER_SIGNAL);
        struct thread *a = enter(first);
        CHECK(CALL(counter_wait, waiter, 1) == WAIT_BLOCKED);
        leave(a);
        CHECK(CALL(close, second) == VX_OK && blocked(a));
        if (attenuated)
            CHECK(CALL(attenuate, c, VX_R_COUNTER_WAIT) == VX_OK);
        else
            CHECK(CALL(close, c) == VX_OK);
        CHECK(!blocked(a) && status_of(a) == VX_OK && a->regs.r[9] == VX_COUNTER_GONE);
        finish(a);
    }

    uint64_t c = new_counter(0);
    struct thread *a = enter(first);
    CHECK(CALL(counter_wait, c, 1) == WAIT_BLOCKED);
    leave(a);
    struct counter *counter = (struct counter *)object_of(c);
    object_end(&counter->object);
    settle();
    CHECK(!blocked(a) && status_of(a) == VX_REVOKED);
    finish(a);
}

static void test_counter_many(void)
{
    boot();
    uint64_t c = new_counter(0);
    struct counter *counter = (struct counter *)object_of(c);
    static struct thread *t[50];
    for (int i = 0; i < 50; i++) {
        t[i] = enter(first);
        CHECK(CALL(counter_wait, c, (uint64_t)i + 1) == WAIT_BLOCKED);
        leave(t[i]);
    }
    CHECK(counter_signal(counter, 40, 0) == VX_OK);
    CHECK(!blocked(t[31]) && blocked(t[32]) && counter->line.walking);
    CHECK(counter_signal(counter, 45, 0) == VX_OK && counter->line.again);
    settle();
    for (int i = 0; i < 50; i++)
        CHECK(blocked(t[i]) == (i >= 45));
    CHECK(!counter->line.walking);
    // Closed with a walk pending: the rest are told.
    CHECK(counter_signal(counter, 46, 0) == VX_OK);
    for (int i = 0; i < 46; i++)
        finish(t[i]);
    CHECK(CALL(close, c) == VX_OK);
    settle();
    for (int i = 46; i < 50; i++) {
        CHECK(!blocked(t[i]));
        finish(t[i]);
    }
}

static void test_counter_waitset(void)
{
    boot();
    uint64_t set = new_set(), c = new_counter(0);
    uint64_t no_wait = weaker(c, VX_R_COUNTER_SIGNAL);
    CHECK(CALL(waitset_watch, set, no_wait, 1, 1, 0) == VX_NO_RIGHTS);
    CHECK(CALL(close, no_wait) == VX_OK);
    CHECK(CALL(waitset_watch, set, c, 1, 50, 5) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);
    struct thread *a = enter(first);
    CHECK(CALL(waitset_wait, set, EVENTS, 8) == WAIT_BLOCKED);
    leave(a);
    CHECK(CALL(counter_signal, c, 4, 0) == VX_OK && blocked(a));
    CHECK(CALL(counter_signal, c, 5, 0) == VX_OK && !blocked(a));
    CHECK(resume(a) == VX_OK && a->regs.r[8] == 1);
    CHECK(event_at(0).cookie == 50 && event_at(0).bits == 1 && event_at(0).kind == VX_KIND_COUNTER);
    // A higher threshold arms it again; a status is ready whatever it is.
    CHECK(CALL(waitset_watch, set, c, 1, 50, 100) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_WOULD_BLOCK);
    CHECK(CALL(counter_signal, c, 5, VX_COUNTER_OK) == VX_OK);
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_OK && RESULT == 1);
    CHECK(CALL(close, c) == VX_OK);
    settle();
    CHECK(CALL(waitset_wait, set, EVENTS, 8, 1) == VX_OK &&
          event_at(0).kind == (VX_KIND_COUNTER | VX_EVENT_GONE));
    finish(a);
}

// ---- pressure and the log: bound signals ----

static uint64_t free_pages(struct domain *d)
{
    return (account_limit(d->account) - account_used(d->account)) / PAGE_SIZE;
}

// The signal's bits, taken, once deferred raises have run.
static uint64_t taken(uint64_t signal)
{
    settle();
    uint32_t status = CALL(signal_wait, signal, UINT64_MAX, 1);
    CHECK(status == VX_OK || status == VX_WOULD_BLOCK);
    return status == VX_OK ? RESULT : 0;
}

static void test_pressure(void)
{
    boot();
    uint64_t s = new_signal(), r = new_signal();
    CHECK(CALL(pressure_bind, s, s, 1, 1) == VX_BAD_HANDLE); // there are no leases
    CHECK(CALL(pressure_bind, 999, s, 1, 1) == VX_BAD_HANDLE);
    CHECK(CALL(pressure_bind, 0, 999, 1, 1) == VX_BAD_HANDLE);
    CHECK(CALL(pressure_bind, 0, own_domain, 1, 1) == VX_BAD_HANDLE);
    CHECK(CALL(pressure_bind, 0, 0, 1, 1) == VX_BAD_HANDLE);
    CHECK(CALL(pressure_bind, 0, weaker(s, VX_R_SIGNAL_WAIT), 1, 1) == VX_NO_RIGHTS);
    CHECK(CALL(pressure_bind, 0, s, 0, 1) == VX_OK); // nothing to unbind
    // Already short: raised at once.
    CHECK(CALL(pressure_bind, 0, s, 4, UINT64_MAX) == VX_OK);
    CHECK(taken(s) == 4);

    // Raised as the free part falls under the mark, each time it does.
    uint64_t low = free_pages(first) - 10;
    CHECK(CALL(pressure_bind, 0, s, 1, low) == VX_OK);
    CHECK(CALL(pressure_bind, 0, r, 2, low - 100) == VX_OK);
    CHECK(taken(s) == 0);
    CHECK(account_charge(first->account, 20 * PAGE_SIZE) == VX_OK);
    CHECK(taken(s) == 1 && taken(r) == 0);
    CHECK(account_charge(first->account, PAGE_SIZE) == VX_OK);
    CHECK(taken(s) == 0); // under it already
    account_uncharge(first->account, 21 * PAGE_SIZE);
    // A child's budget is taken from this one.
    struct domain *d;
    CHECK(domain_new(first, 0, HIGH, 20 * PAGE_SIZE, &d) == VX_OK);
    CHECK(taken(s) == 1);
    domain_kill(d, VX_CAUSE_KILLED, 0);
    settle();
    object_drop(&d->object);

    // Unbound with a raise owed: it does not come.
    CHECK(account_charge(first->account, 20 * PAGE_SIZE) == VX_OK);
    CHECK(CALL(pressure_bind, 0, s, 0, 0) == VX_OK);
    CHECK(taken(s) == 0);
    account_uncharge(first->account, 20 * PAGE_SIZE);

    // 16 a scope; a signal that ends gives its place back.
    static uint64_t signal[VX_BINDINGS_MAX + 1];
    CHECK(CALL(pressure_bind, 0, r, 0, 0) == VX_OK);
    for (int i = 0; i <= VX_BINDINGS_MAX; i++)
        signal[i] = new_signal();
    for (int i = 0; i < VX_BINDINGS_MAX; i++)
        CHECK(CALL(pressure_bind, 0, signal[i], 1, 0) == VX_OK);
    CHECK(CALL(pressure_bind, 0, signal[VX_BINDINGS_MAX], 1, 0) == VX_LIMIT);
    CHECK(CALL(pressure_bind, 0, signal[0], 2, 0) == VX_OK); // replacing is not adding
    CHECK(CALL(close, signal[1]) == VX_OK);
    settle();
    CHECK(CALL(pressure_bind, 0, signal[VX_BINDINGS_MAX], 1, 0) == VX_OK);

    object_end(object_of(s));
    CHECK(CALL(pressure_bind, 0, s, 1, 1) == VX_REVOKED);
}

static void test_pressure_short(void)
{
    boot();
    uint64_t s = new_signal();
    uint64_t left = account_limit(first->account) - account_used(first->account);
    CHECK(account_charge(first->account, left) == VX_OK);
    CHECK(CALL(pressure_bind, 0, s, 1, 1) == VX_BUDGET);
    account_uncharge(first->account, left);
    while (frame_alloc(0)) {
    }
    CHECK(CALL(pressure_bind, 0, s, 1, 1) == VX_NO_MEMORY);
}

static void test_log_watch(void)
{
    boot();
    CHECK(log_init(first->account) == VX_OK);
    struct memory *m = log_memory();
    uint64_t log = 0;
    CHECK(m && handle_install(&first->handles, &m->object,
                              VX_R_GRANT | VX_R_INSPECT | VX_R_MEMORY_MAP_READ, &log) == VX_OK);
    uint64_t s = new_signal();
    CHECK(CALL(mem_create, 0, 0, 1) == VX_OK);
    CHECK(CALL(log_watch, RESULT, s, 1) == VX_INVALID); // not the log
    CHECK(CALL(log_watch, s, s, 1) == VX_BAD_HANDLE);
    CHECK(CALL(log_watch, log, log, 1) == VX_BAD_HANDLE);
    CHECK(CALL(log_watch, weaker(log, VX_R_INSPECT), s, 1) == VX_NO_RIGHTS);
    CHECK(CALL(log_watch, log, weaker(s, VX_R_SIGNAL_WAIT), 1) == VX_NO_RIGHTS);
    CHECK(CALL(log_watch, log, s, 0) == VX_OK);
    CHECK(CALL(log_watch, log, s, 8) == VX_OK);
    CHECK(taken(s) == 0); // only what is published from now on

    // A reader is woken, not left to poll.
    struct thread *a = enter(first);
    CHECK(CALL(signal_wait, s, 8) == WAIT_BLOCKED);
    leave(a);
    log_write(1, 0, "one", 3);
    log_write(1, 0, "two", 3);
    settle();
    CHECK(!blocked(a) && a->regs.r[8] == 8);
    finish(a);
    log_write(1, 0, "three", 5);
    CHECK(taken(s) == 8);
    CHECK(CALL(log_watch, log, s, 0) == VX_OK);
    log_write(1, 0, "four", 4);
    CHECK(taken(s) == 0);
    // The panic record's copy of the last of them.
    struct vx_log_record tail[2];
    CHECK(log_tail(tail, 2) == 2 && tail[1].length == 4 && !memcmp(tail[1].text, "four", 4));

    static uint64_t signal[VX_BINDINGS_MAX + 1];
    for (int i = 0; i <= VX_BINDINGS_MAX; i++)
        signal[i] = new_signal();
    for (int i = 0; i < VX_BINDINGS_MAX; i++)
        CHECK(CALL(log_watch, log, signal[i], 1) == VX_OK);
    CHECK(CALL(log_watch, log, signal[VX_BINDINGS_MAX], 1) == VX_LIMIT);
    CHECK(CALL(close, signal[0]) == VX_OK);
    settle();
    log_write(1, 0, "five", 4); // the dead one's raise goes nowhere
    settle();
    CHECK(CALL(log_watch, log, signal[VX_BINDINGS_MAX], 1) == VX_OK);
}

// Everything goes back: objects, records and charges.
static void test_balance(void)
{
    boot();
    uint64_t before = account_used(first->account);
    struct domain *d;
    CHECK(domain_new(first, 0, HIGH, 8 * MIB, &d) == VX_OK);
    struct thread *t = enter(d);
    CHECK(CALL(signal_create, 0) == VX_OK);
    uint64_t s = RESULT;
    CHECK(CALL(waitset_create, 0) == VX_OK);
    uint64_t set = RESULT;
    CHECK(CALL(waitset_watch, set, s, 1) == VX_OK);
    CHECK(CALL(doorbell_create, s, 1, 2) == VX_OK);
    uint64_t c = new_counter(0);
    CHECK(CALL(counter_page, c) == VX_OK);
    CHECK(CALL(waitset_watch, set, c, 1, 1, 9) == VX_OK);
    CHECK(CALL(pressure_bind, 0, s, 8, UINT64_MAX) == VX_OK);
    CHECK(CALL(waitset_wait, set, 0x1000, 8) == VX_INVALID);
    CHECK(CALL(signal_wait, s, 4) == WAIT_BLOCKED);
    leave(t);
    domain_kill(d, VX_CAUSE_KILLED, 0);
    settle();
    sched_next();
    settle();
    CHECK(domain_is_dead(d));
    object_drop(&t->object);
    object_drop(&d->object);
    settle();
    CHECK(account_used(first->account) == before);
}

int main(void)
{
    test_heap();
    test_leeway();
    test_signal();
    test_signal_ended();
    test_many_waiters();
    test_cancel();
    test_cancel_rights();
    test_doorbell();
    test_doorbell_death();
    test_short();
    test_addr();
    test_addr_many();
    test_waitset();
    test_waitset_bounds();
    test_waitset_memory();
    test_counter();
    test_counter_gone();
    test_counter_many();
    test_counter_waitset();
    test_pressure();
    test_pressure_short();
    test_log_watch();
    test_balance();
    return TEST_RESULT();
}
