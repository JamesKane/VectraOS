// SPDX-License-Identifier: BSD-2-Clause
// Threads, the scheduler and the system calls against the host machine.
#include <kbase/asid.h>
#include <kbase/ipc.h>
#include <kbase/panicrec.h>
#include <kbase/trace.h>
#include <kbase/random.h>
#include <kbase/signal.h>
#include <kbase/syscall.h>
#include <kbase/waitset.h>
#include <rt/test.h>

#include <pthread.h>

#include "host/kbase/machine.inc"

#define MIB (UINT64_C(1) << 20)
#define MS UINT64_C(1000000)

static struct domain *first;
static uint32_t ended_cause;
static uint64_t ended_code;

static void ended(uint32_t cause, uint64_t code)
{
    ended_cause = cause;
    ended_code = code;
}

static void boot(unsigned cores)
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
    sched_init(cores);
    host_core = 0;
    host_now = MS;
    ended_cause = 0;
    domain_first_ended = ended;
    CHECK(domain_first(32 * MIB, &first) == VX_OK);
}

static struct thread *spawn(struct domain *d, unsigned priority, uint32_t budget_us,
                            uint32_t period_us)
{
    struct sched *s;
    struct thread *t;
    CHECK(sched_new(d->account, VX_SCHED_TIMESHARE, priority, 2000, budget_us, period_us, &s) ==
          VX_OK);
    CHECK(thread_new(d, s, USER_BASE, USER_BASE + MIB, 0, 0, &t) == VX_OK);
    object_drop(&s->object);
    return t;
}

static struct thread *run_on(unsigned core)
{
    host_core = core;
    return sched_next();
}

static void settle(void)
{
    for (int i = 0; i < 100000 && object_work(8, 1); i++) {
    }
}

static void test_order(void)
{
    boot(1);
    struct thread *low = spawn(first, 3, 0, 0), *a = spawn(first, 5, 0, 0),
                  *b = spawn(first, 5, 0, 0);
    CHECK(sched_start(low) && sched_start(a) && sched_start(b) && !sched_start(a));
    CHECK(run_on(0) == a);
    CHECK(host_space[0] == &first->space);
    CHECK(run_on(0) == a); // nothing outranks it and its slice lasts
    CHECK(host_timer[0] == host_now + 2 * MS);
    host_now += 2 * MS; // the quantum is used
    CHECK(run_on(0) == b);
    sched_give_way();
    CHECK(run_on(0) == a);
    CHECK(thread_cpu(a) == 2 * MS);
    host_now += MS;
    CHECK(thread_cpu(a) == 3 * MS); // running: the time so far counts
    struct thread *high = spawn(first, 9, 0, 0);
    CHECK(sched_start(high));
    CHECK(run_on(0) == high);
    // Outranked, a kept its turn.
    sched_exit(0);
    CHECK(run_on(0) == a);
    sched_exit(0);
    CHECK(run_on(0) == b);
    sched_exit(0);
    CHECK(run_on(0) == low);
    CHECK(atomic_load(&first->cpu_ns) == 3 * MS);
    object_drop(&low->object);
    object_drop(&a->object);
    object_drop(&b->object);
    object_drop(&high->object);
}

static void test_budget(void)
{
    boot(1);
    struct thread *spinner = spawn(first, 5, 1000, 10000), *other = spawn(first, 3, 0, 0);
    sched_start(spinner);
    sched_start(other);
    CHECK(run_on(0) == spinner);
    CHECK(host_timer[0] == host_now + MS); // the budget, sooner than the slice
    host_now += MS;
    CHECK(run_on(0) == other); // throttled
    CHECK(atomic_load(&spinner->state) == THREAD_THROTTLED);
    CHECK(run_on(0) == other);
    host_now += 9 * MS; // the next period
    sched_timer();
    CHECK(atomic_load(&spinner->state) == THREAD_READY);
    CHECK(run_on(0) == spinner);
    // Late by several periods: one budget, not several.
    host_now += MS;
    CHECK(run_on(0) == other);
    host_now += 55 * MS;
    sched_timer();
    CHECK(run_on(0) == spinner);
    CHECK(host_timer[0] == host_now + MS);
    // Unlimited while throttled: ready at once.
    host_now += MS;
    CHECK(run_on(0) == other);
    sched_configure(atomic_load(&spinner->sched), 5, 2000, 0, 0);
    CHECK(run_on(0) == spinner);
    // Killed while throttled: ended without running.
    sched_configure(atomic_load(&spinner->sched), 5, 2000, 500, 10000);
    host_now += 2 * MS;
    CHECK(run_on(0) == other);
    CHECK(atomic_load(&spinner->state) == THREAD_THROTTLED);
    thread_kill(spinner);
    CHECK(atomic_load(&spinner->state) == THREAD_EXITED);
    object_drop(&spinner->object);
    object_drop(&other->object);
}

// The context is made unlimited after a thread is charged out and before it is
// set to wait: it does not wait for the refill that was.
static void unlimit(struct thread *t)
{
    sched_test_between = nullptr;
    sched_configure(atomic_load(&t->sched), 5, 2000, 0, 0);
}

static void reprioritise(struct thread *t)
{
    sched_test_between = nullptr;
    sched_configure(atomic_load(&t->sched), 9, 2000, 0, 0);
}

static void test_races(void)
{
    boot(1);
    struct thread *spinner = spawn(first, 5, 1000, 10000), *other = spawn(first, 3, 0, 0);
    sched_start(spinner);
    sched_start(other);
    CHECK(run_on(0) == spinner);
    host_now += MS;
    sched_test_between = unlimit;
    CHECK(run_on(0) == spinner && !sched_test_between);
    // Two changes of priority: the older one's computation does not win.
    sched_test_between = reprioritise;
    sched_configure(atomic_load(&spinner->sched), 7, 2000, 0, 0);
    CHECK(spinner->base_priority == 9);
    thread_kill(spinner);
    CHECK(run_on(0) == other);
    object_drop(&spinner->object);
    object_drop(&other->object);
}

static void test_cores(void)
{
    boot(4);
    struct thread *t[6];
    for (int i = 0; i < 6; i++) {
        t[i] = spawn(first, 5, 0, 0);
        sched_start(t[i]);
    }
    // Spread over the cores, and no thread on two.
    struct thread *on[4];
    for (unsigned c = 0; c < 4; c++) {
        on[c] = run_on(c);
        CHECK(on[c] != nullptr);
        for (unsigned k = 0; k < c; k++)
            CHECK(on[k] != on[c]);
    }
    // A core with nothing of its own takes from the busiest.
    host_core = 2;
    sched_exit(0);
    struct thread *next = run_on(2);
    CHECK(next != nullptr);
    host_core = 2;
    sched_exit(0);
    CHECK(run_on(2) != nullptr);
    // Killing a running thread kicks its core, which drops it on the way out.
    unsigned kicks = host_kicks[1];
    host_core = 0;
    thread_kill(on[1]);
    CHECK(host_kicks[1] == kicks + 1);
    CHECK(run_on(1) != on[1]);
    CHECK(atomic_load(&on[1]->state) == THREAD_EXITED);
    for (int i = 0; i < 6; i++)
        object_drop(&t[i]->object);
}

// ---- through the system calls ----

struct result {
    uint32_t status;
    uint64_t r[4];
    unsigned rewinds;
};

// Runs a call of the current thread to its end.
static struct result call(uint64_t number, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                          uint64_t a4, uint64_t a5)
{
    struct thread *t = sched_current();
    CHECK(t != nullptr);
    uint64_t in[7] = {number, a0, a1, a2, a3, a4, a5};
    memcpy(t->regs.r, in, sizeof in);
    t->regs.r[7] = 999;
    t->regs.r[12] = 0;
    for (int i = 0; i < 100000; i++) {
        unsigned before = (unsigned)t->regs.r[12];
        syscall();
        if (t->regs.r[12] == before)
            break;
    }
    struct result res = {.status = (uint32_t)t->regs.r[7], .rewinds = (unsigned)t->regs.r[12]};
    memcpy(res.r, &t->regs.r[8], sizeof res.r);
    return res;
}

#define CALL(op, ...) call(VX_OP_##op, __VA_ARGS__)

static uint64_t own_domain;

static void start_one(void)
{
    boot(1);
    struct thread *t = spawn(first, 5, 0, 0);
    sched_start(t);
    CHECK(run_on(0) == t);
    object_drop(&t->object);
    CHECK(object_hold(&first->object));
    CHECK(handle_install(&first->handles, &first->object,
                         VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL |
                             VX_R_DOMAIN_MAP | VX_R_DOMAIN_SPAWN,
                         &own_domain) == VX_OK);
}

static void test_calls(void)
{
    start_one();
    struct result r = CALL(thread_self, 0, 0, 0, 0, 0, 0);
    CHECK(r.status == VX_OK && r.r[0] == sched_current()->id);
    CHECK(call(0, 0, 0, 0, 0, 0, 0).status == VX_INVALID);
    CHECK(call(1000, 0, 0, 0, 0, 0, 0).status == VX_INVALID);
    CHECK(CALL(platform_framebuffer, 0, 0, 0, 0, 0, 0).status == VX_UNSUPPORTED); // not yet made

    // Handles: the check order.
    CHECK(CALL(info, 12345, 0, 0, 0, 0, 0).status == VX_BAD_HANDLE);
    r = CALL(mem_create, 0, 0, 16, 0, 0, 0);
    CHECK(r.status == VX_OK);
    uint64_t m = r.r[0];
    r = CALL(info, m, 0, 0, 0, 0, 0);
    CHECK(r.status == VX_OK && r.r[0] == VX_KIND_MEMORY && r.r[2] == 16);
    CHECK(CALL(domain_info, m, 0, 0, 0, 0, 0).status == VX_BAD_HANDLE);
    r = CALL(copy, m, VX_R_INSPECT, 0, 0, 0, 0);
    CHECK(r.status == VX_OK);
    uint64_t weak = r.r[0];
    CHECK(CALL(map, own_domain, weak, 0, PAGE_SIZE, 0, VX_MAP_READ).status == VX_NO_RIGHTS);
    CHECK(CALL(attenuate, weak, VX_R_GRANT, 0, 0, 0, 0).status == VX_INVALID);
    CHECK(CALL(attenuate, weak, 0, 0, 0, 0, 0).status == VX_OK);
    CHECK(CALL(info, weak, 0, 0, 0, 0, 0).status == VX_NO_RIGHTS);
    CHECK(CALL(close, weak, 0, 0, 0, 0, 0).status == VX_OK);
    CHECK(CALL(close, weak, 0, 0, 0, 0, 0).status == VX_BAD_HANDLE);

    // Memory: map, protect, unmap.
    r = CALL(map, own_domain, m, 0, 16 * PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE);
    CHECK(r.status == VX_OK);
    uint64_t va = r.r[0];
    CHECK(CALL(map, own_domain, m, 1, PAGE_SIZE, 0, VX_MAP_READ).status == VX_INVALID);
    CHECK(CALL(map, own_domain, m, 0, PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_EXEC).status ==
          VX_NO_RIGHTS);
    thread_fault(va, VX_MAP_WRITE, 0);
    CHECK(!atomic_load(&sched_current()->kill));
    CHECK(CALL(protect, own_domain, va, 16 * PAGE_SIZE, VX_MAP_READ, 0, 0).status == VX_OK);
    CHECK(space_copy_out(&first->space, va, "x", 1) == VX_INVALID);
    CHECK(CALL(unmap, own_domain, va, 100, 0, 0, 0).status == VX_INVALID);
    CHECK(CALL(unmap, own_domain, va, 16 * PAGE_SIZE, 0, 0, 0).status == VX_OK);

    // Long work runs again until it is whole.
    r = CALL(mem_create, 0, 0, 500, VX_MEM_EAGER, 0, 0);
    CHECK(r.status == VX_OK && r.rewinds >= 7);
    uint64_t eager = r.r[0];
    r = CALL(map, own_domain, eager, 0, 500 * PAGE_SIZE, 0, VX_MAP_READ);
    r = CALL(unmap, own_domain, r.r[0], 500 * PAGE_SIZE, 0, 0, 0);
    CHECK(r.status == VX_OK);
    r = CALL(mem_create, 0, 0, 0, VX_MEM_RESIZABLE, 1000, 0);
    CHECK(r.status == VX_OK);
    uint64_t grows = r.r[0];
    r = CALL(mem_resize, grows, 700, 0, 0, 0, 0);
    CHECK(r.status == VX_OK && r.r[0] == 0 && r.rewinds >= 1);
    r = CALL(mem_resize, grows, 3, 0, 0, 0, 0);
    CHECK(r.status == VX_OK && r.r[0] == 700);
    CHECK(sched_current()->op.number == 0);
    CHECK(CALL(mem_create, 0, 0, 1 << 20, VX_MEM_EAGER, 0, 0).status == VX_BUDGET);
    CHECK(sched_current()->op.number == 0);

    // Scheduling arguments.
    CHECK(CALL(sched_create, 3, 5, 2000, 0, 0, 0).status == VX_INVALID);
    CHECK(CALL(sched_create, VX_SCHED_FIXED, 5, 999, 0, 0, 0).status == VX_INVALID);
    CHECK(CALL(sched_create, VX_SCHED_FIXED, 5, 2000, 2000, 1000, 0).status == VX_INVALID);
    r = CALL(sched_create, VX_SCHED_FIXED, 4, 2000, 0, 0, 0);
    CHECK(r.status == VX_OK);
    uint64_t context = r.r[0];
    r = CALL(sched_info, context, 0, 0, 0, 0, 0);
    CHECK(r.r[0] == (VX_SCHED_FIXED | UINT64_C(4) << 32) && r.r[1] == 2000);

    // A thread: created, started once, seen, exits.
    r = CALL(thread_create, own_domain, context, USER_BASE, USER_BASE + 8, 0, 0);
    CHECK(r.status == VX_INVALID);
    r = CALL(thread_create, own_domain, context, USER_BASE, USER_BASE + 64, 7, 0);
    CHECK(r.status == VX_OK);
    uint64_t thread = r.r[0];
    CHECK(CALL(thread_create, own_domain, context, USER_BASE, USER_BASE + 64, 7, 0).status ==
          VX_BUSY);
    CHECK(CALL(thread_info, thread, 0, 0, 0, 0, 0).r[0] == VX_THREAD_CREATED);
    CHECK(CALL(thread_start, thread, 0, 0, 0, 0, 0).status == VX_OK);
    CHECK(CALL(thread_start, thread, 0, 0, 0, 0, 0).status == VX_BUSY);
    CHECK(CALL(thread_info, thread, 0, 0, 0, 0, 0).r[0] == VX_THREAD_READY);

    // A child domain: budget, kill, info.
    CHECK(CALL(domain_create, 0, 256, 100, 0, 0, 0).status == VX_INVALID);
    CHECK(CALL(domain_create, 0, 5, 1 << 20, 0, 0, 0).status == VX_BUDGET);
    r = CALL(domain_create, 0, 4, 256, 0, 0, 0);
    CHECK(r.status == VX_OK);
    uint64_t child = r.r[0];
    r = CALL(domain_info, child, 0, 0, 0, 0, 0);
    CHECK(r.r[1] == VX_CAUSE_LIVE && r.r[3] > 0);
    CHECK(CALL(domain_kill, child, 42, 0, 0, 0, 0).status == VX_OK);
    settle();
    r = CALL(domain_info, child, 0, 0, 0, 0, 0);
    CHECK(r.r[1] == VX_CAUSE_KILLED && r.r[0] == 42);
    CHECK(CALL(map, child, m, 0, PAGE_SIZE, 0, VX_MAP_READ).status == VX_REVOKED);
    CHECK(CALL(close, child, 0, 0, 0, 0, 0).status == VX_OK);

    // Log and randomness.
    r = CALL(map, own_domain, m, 0, PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE);
    va = r.r[0];
    CHECK(space_copy_out(&first->space, va, "hello", 5) == VX_OK);
    CHECK(CALL(log_write, 1, va, 5, 0, 0, 0).status == VX_OK);
    CHECK(CALL(log_write, 1, va, 161, 0, 0, 0).status == VX_INVALID);
    CHECK(CALL(log_write, 1, 0, 5, 0, 0, 0).status == VX_INVALID);
    random_add("seed", 4, true);
    CHECK(CALL(random_read, va, 256, 0, 0, 0, 0).status == VX_OK);
    CHECK(CALL(random_add, va, 16, 0, 0, 0, 0).status == VX_OK);

    // The first domain's end.
    struct thread *last = sched_current();
    r = CALL(domain_exit, 3, 0, 0, 0, 0, 0);
    CHECK(last->exiting); // gone at this kernel exit, before any job runs
    CHECK(run_on(0) == nullptr);
    settle();
    CHECK(ended_cause == VX_CAUSE_EXIT && ended_code == 3);
}

// The last thread out ends its domain with its code; a fault ends it too.
static void test_ends(void)
{
    start_one();
    struct domain *child;
    CHECK(domain_new(first, 0, 5, MIB, &child) == VX_OK);
    struct thread *t = spawn(child, 7, 0, 0);
    CHECK(atomic_load(&t->priority) == 5); // the domain's ceiling
    sched_start(t);
    sched_give_way();
    CHECK(run_on(0) == t);
    sched_exit(11);
    CHECK(run_on(0) != t);
    settle();
    CHECK(domain_is_dead(child) && child->cause == VX_CAUSE_EXIT && child->end_code == 11);
    object_drop(&t->object);
    object_drop(&child->object);

    CHECK(domain_new(first, 0, 5, MIB, &child) == VX_OK);
    struct thread *x = spawn(child, 5, 0, 0), *y = spawn(child, 5, 0, 0);
    sched_start(x);
    sched_start(y);
    sched_give_way();
    CHECK(run_on(0) == x);
    thread_fault(0x1234000, VX_MAP_READ, USER_BASE);
    settle(); // the walk ends y, which is queued, and marks x, which runs
    CHECK(!domain_is_dead(child));
    CHECK(run_on(0) != x);
    settle();
    CHECK(domain_is_dead(child) && child->cause == VX_CAUSE_FAULT);
    CHECK(child->end_code == (VX_END_FAULT | 0x1234000));
    CHECK(atomic_load(&y->state) == THREAD_EXITED);
    object_drop(&x->object);
    object_drop(&y->object);
    object_drop(&child->object);
}

// A tiny id space rolls over: ids are reused only after every core flushed.
static void test_asid(void)
{
    host_boot();
    asid_init(4);
    _Atomic uint64_t tag[5] = {0};
    host_flushed_all = 0;
    CHECK(asid_get(&tag[0]) == 1 && asid_get(&tag[1]) == 2 && asid_get(&tag[2]) == 3);
    CHECK(asid_get(&tag[0]) == 1 && host_flushed_all == 0);
    CHECK(asid_get(&tag[3]) == 1 && host_flushed_all == 1);
    CHECK(asid_current(atomic_load(&tag[0])) == 0); // of the old generation
    CHECK(asid_get(&tag[0]) == 2);
}

static void test_panic_record(void)
{
    static alignas(8) uint8_t range[4096];
    struct panic_writer w;
    panicrec_begin(&w, range, sizeof range);
    CHECK(!panicrec_valid(range, sizeof range)); // not until it is whole
    panicrec_section(&w, PANIC_MESSAGE, "boom", 4);
    static const uint8_t big[8192];
    panicrec_section(&w, PANIC_LOG, big, sizeof big); // cut to what fits
    panicrec_section(&w, PANIC_TRACE, big, 8);        // no room left
    panicrec_end(&w, &(struct panic_header){.sequence = 7, .core = 2});
    CHECK(panicrec_valid(range, sizeof range));
    size_t at = 0;
    struct panic_section s;
    const void *data = panicrec_next(range, &at, &s);
    CHECK(data && s.tag == PANIC_MESSAGE && s.length == 4 && !memcmp(data, "boom", 4));
    CHECK(panicrec_next(range, &at, &s) && s.tag == PANIC_LOG && s.length > 3000);
    CHECK(!panicrec_next(range, &at, &s));
    range[60] ^= 1;
    CHECK(!panicrec_valid(range, sizeof range));
    range[60] ^= 1;
    ((struct panic_header *)range)->state = PANIC_SHOWN; // not covered by the CRC
    CHECK(panicrec_valid(range, sizeof range));
    ((struct panic_header *)range)->length = 1 << 20;
    CHECK(!panicrec_valid(range, sizeof range));
}

static void test_trace(void)
{
    static alignas(64) uint8_t memory[65536];
    CHECK(trace_bytes() <= sizeof memory);
    CHECK(trace_init(0, memory));
    trace_event(TRACE_IRQ, 1, 27, 0);
    struct trace_record out[4];
    CHECK(trace_read(0, out, 4) == 0); // masked off
    atomic_store(&trace_mask, 1u << TRACE_IRQ);
    for (unsigned i = 0; i < TRACE_SLOTS + 10; i++)
        trace_event(TRACE_IRQ, 1, i, 0);
    CHECK(trace_read(0, out, 4) == 4);
    CHECK(out[0].a == TRACE_SLOTS + 6 && out[3].a == TRACE_SLOTS + 9 && out[0].kind == TRACE_IRQ);
    atomic_store(&trace_mask, 0);
}

static struct timer moving;
static _Atomic bool moving_over;

static void *canceller(void *unused)
{
    (void)unused;
    host_core = 2;
    while (!atomic_load(&moving_over))
        timer_cancel(&moving);
    return nullptr;
}

// A timer armed on one core, then another, while a third core cancels it: the
// canceller takes the lock of the heap the node is in, not of the one it was in.
static void test_timer_moves(void)
{
    boot(3);
    moving = (struct timer){.kind = TIMER_THREAD};
    atomic_store(&moving_over, false);
    pthread_t other;
    CHECK(pthread_create(&other, nullptr, canceller, nullptr) == 0);
    for (unsigned i = 0; i < 300000; i++) {
        host_core = i & 1;
        timer_arm(&moving, host_now + MS, 0);
        timer_cancel(&moving);
        CHECK(!moving.in_heap);
    }
    atomic_store(&moving_over, true);
    CHECK(pthread_join(other, nullptr) == 0);
    host_core = 0;
}

// ---- handover when the waker is about to block (M01-4 §4.6) ----

static uint64_t page, endpoint; // a message page, and an endpoint
static struct thread *client, *server;

#define RECEIVED page // struct vx_received, and a call's reply
#define SENT (page + 1024)

static unsigned kicks(void)
{
    unsigned n = 0;
    for (unsigned i = 0; i < 8; i++)
        n += host_kicks[i];
    return n;
}

static uint64_t token(void)
{
    struct vx_received r;
    CHECK(space_copy_in(&first->space, &r, RECEIVED, sizeof r) == VX_OK);
    return r.token;
}

// Four cores, three of them idle: the client runs on core 0, and the server has
// gone to sleep in recv on core 1.
static void pair(void)
{
    boot(4);
    client = spawn(first, 5, 0, 0);
    sched_start(client);
    CHECK(run_on(0) == client);
    CHECK(object_hold(&first->object));
    CHECK(handle_install(&first->handles, &first->object,
                         VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_MAP,
                         &own_domain) == VX_OK);
    struct result r = CALL(mem_create, 0, 0, 1, 0, 0, 0);
    CHECK(r.status == VX_OK);
    r = CALL(map, own_domain, r.r[0], 0, PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE);
    CHECK(r.status == VX_OK);
    page = r.r[0];
    r = CALL(endpoint_create, 0, 0, 0, 0, 0, 0);
    CHECK(r.status == VX_OK);
    endpoint = r.r[0];
    server = spawn(first, 5, 0, 0);
    sched_start(server);
    CHECK(run_on(1) == server);
    CALL(recv, endpoint, RECEIVED, 0, 0, 0, 0);
    CHECK(atomic_load(&server->state) == THREAD_BLOCKED);
    CHECK(run_on(1) == nullptr);
    host_core = 0;
}

static void unpair(void)
{
    object_drop(&client->object);
    object_drop(&server->object);
}

// The client's call, and the server entered on core 0 with its recv completed.
static void call_over(void)
{
    CALL(call, endpoint, SENT, RECEIVED, 0, 0, 0);
    CHECK(atomic_load(&client->state) == THREAD_BLOCKED);
    CHECK(run_on(0) == server);
    CHECK(CALL(recv, endpoint, RECEIVED, 0, 0, 0, 0).status == VX_OK);
}

static void released(struct notice *n)
{
    (void)n;
}

static void test_handover_blocking(void)
{
    pair();
    unsigned before = kicks();
    call_over(); // the call hands over
    CHECK(kicks() == before);
    // So does the reply half of reply_recv.
    CALL(reply_recv, token(), SENT, endpoint, RECEIVED, 0, 0);
    CHECK(atomic_load(&server->state) == THREAD_BLOCKED);
    CHECK(run_on(0) == client);
    CHECK(kicks() == before);
    unpair();

    // A plain reply does not.
    pair();
    call_over();
    before = kicks();
    CHECK(CALL(reply, token(), SENT, 0, 0, 0, 0).status == VX_OK);
    CHECK(atomic_load(&client->queued_core) != 0 && kicks() == before + 1);
    unpair();

    // Nor does a notice.
    pair();
    static struct notice notice;
    notice = (struct notice){.tag = VX_TAG_CALL_GONE, .release = released};
    PINNED p = {0};
    CHECK(handle_get(&first->handles, endpoint, UINT32_MAX, &p) == VX_OK);
    before = kicks();
    CHECK(endpoint_post((struct endpoint *)p.object, &notice));
    CHECK(atomic_load(&server->queued_core) == 1 && kicks() == before + 1);
    CHECK(run_on(1) == server);
    CHECK(CALL(recv, endpoint, RECEIVED, 0, 0, 0, 0).status == VX_OK);
    unpair();

    // A waker with no slice left hands nothing over.
    pair();
    host_now += 2 * MS;
    before = kicks();
    CALL(call, endpoint, SENT, RECEIVED, 0, 0, 0);
    CHECK(atomic_load(&server->queued_core) == 1 && kicks() == before + 1);
    unpair();
}

// The guess was wrong: whatever the core runs instead, an idle core is woken
// for the heir.
static void test_handover_released(void)
{
    // The waker does not block: another call was already queued.
    pair();
    struct thread *other = spawn(first, 5, 0, 0);
    sched_start(other);
    CHECK(run_on(2) == other);
    host_core = 0;
    call_over(); // the server, on core 0, has the client's call
    CHECK(run_on(2) == other);
    CALL(call, endpoint, SENT, RECEIVED, 0, 0, 0);
    CHECK(run_on(2) == nullptr);
    host_core = 0;
    unsigned before = kicks();
    CHECK(CALL(reply_recv, token(), SENT, endpoint, RECEIVED, 0, 0).status == VX_OK);
    CHECK(kicks() == before && atomic_load(&client->queued_core) == 0);
    CHECK(run_on(0) == server);
    CHECK(kicks() == before + 1);
    CHECK(run_on(3) == client); // taken by the core that was woken
    object_drop(&other->object);
    unpair();

    // The waker is outranked, or blocks with a higher thread queued.
    for (int blocks = 0; blocks < 2; blocks++) {
        pair();
        struct thread *filler[3], *caller = nullptr;
        if (!blocks) { // a second call, queued while the server has the first
            caller = spawn(first, 5, 0, 0);
            sched_start(caller);
            CHECK(run_on(2) == caller);
            host_core = 0;
            call_over();
            CHECK(run_on(2) == caller);
            CALL(call, endpoint, SENT, RECEIVED, 0, 0, 0);
            CHECK(run_on(2) == nullptr);
        }
        // One thread waiting on each other core, so that the next stays here.
        host_core = 0;
        for (int i = 0; i < 3; i++) {
            filler[i] = spawn(first, 1, 0, 0);
            sched_start(filler[i]);
        }
        struct thread *high = spawn(first, 9, 0, 0);
        sched_start(high);
        CHECK(atomic_load(&high->queued_core) == 0);
        unsigned was = kicks();
        if (blocks)
            CALL(call, endpoint, SENT, RECEIVED, 0, 0, 0);
        else
            CHECK(CALL(reply_recv, token(), SENT, endpoint, RECEIVED, 0, 0).status == VX_OK);
        CHECK(kicks() == was);
        CHECK(run_on(0) == high);
        // For the heir; and a waker that did not block is queued again itself.
        CHECK(kicks() == was + (blocks ? 1 : 2));
        struct thread *heir = blocks ? server : client;
        CHECK(atomic_load(&heir->queued_core) == 0);
        for (int i = 0; i < 3; i++)
            object_drop(&filler[i]->object);
        if (caller)
            object_drop(&caller->object);
        object_drop(&high->object);
        unpair();
    }
}

// One pick ends or parks a bounded number of threads; the rest wait for the
// next entry, which the timer makes at once.
static void test_pick_bound(void)
{
    boot(1);
    struct thread *t[20], *low = spawn(first, 3, 0, 0);
    for (int i = 0; i < 20; i++) {
        t[i] = spawn(first, 5, 1000, 100000);
        atomic_load(&t[i]->sched)->left_ns = 0; // picked, it is parked
        sched_start(t[i]);
    }
    sched_start(low);
    static const unsigned parked[] = {8, 16};
    for (int entry = 0; entry < 2; entry++) {
        CHECK(run_on(0) == nullptr);
        CHECK(host_timer[0] == host_now);
        unsigned n = 0;
        for (int i = 0; i < 20; i++)
            n += atomic_load(&t[i]->state) == THREAD_THROTTLED;
        CHECK(n == parked[entry]);
    }
    CHECK(run_on(0) == low);
    for (int i = 0; i < 20; i++)
        object_drop(&t[i]->object);
    object_drop(&low->object);
}

static enum job_result nothing(struct work_node *n)
{
    (void)n;
    return JOB_PARKED;
}

static struct signal *raised;

static enum job_result raises(struct work_node *n)
{
    (void)n;
    signal_raise(raised, 1);
    return JOB_PARKED;
}

// Queued work that wakes a thread onto its own core after that core has found
// nothing to run: no interrupt comes for it, so the timer must bring it back.
static void test_woken_by_late_work(void)
{
    boot(1);
    signal_register();
    CHECK(signal_new(first->account, &raised) == VX_OK);
    struct thread *t = spawn(first, 5, 0, 0);
    CHECK(sched_start(t));
    CHECK(run_on(0) == t);
    uint64_t got = 0;
    CHECK(signal_wait(raised, 1, 0, 0, &got) == WAIT_BLOCKED);
    CHECK(run_on(0) == nullptr);
    // One job more than the way in runs: the last is run after the pick.
    static struct work_node job[9];
    for (unsigned i = 0; i < 9; i++) {
        job[i].step = i < 8 ? nothing : raises;
        work_queue(&job[i], QUEUE_NOTIFY);
    }
    CHECK(run_on(0) == nullptr);
    CHECK(atomic_load(&t->state) == THREAD_READY);
    CHECK(host_timer[0] == host_now);
    CHECK(run_on(0) == t);
    object_drop(&t->object);
    object_drop(&raised->object);
}

// RFC 8439 §2.3.2.
static void test_chacha(void)
{
    uint32_t key[8];
    uint8_t bytes[32], out[64];
    for (int i = 0; i < 32; i++)
        bytes[i] = (uint8_t)i;
    memcpy(key, bytes, 32);
    const uint32_t nonce[3] = {0x09000000, 0x4a000000, 0};
    chacha20_block(key, 1, nonce, out);
    static const uint8_t want[16] = {0x10, 0xf1, 0xe7, 0xe4, 0xd1, 0x3b, 0x59, 0x15,
                                     0x50, 0x0f, 0xdd, 0x1f, 0xa3, 0x20, 0x71, 0xc4};
    CHECK(memcmp(out, want, sizeof want) == 0);
}

int main(void)
{
    test_chacha();
    test_asid();
    test_panic_record();
    test_trace();
    test_order();
    test_budget();
    test_races();
    test_cores();
    test_timer_moves();
    test_woken_by_late_work();
    test_calls();
    test_handover_blocking();
    test_handover_released();
    test_pick_bound();
    test_ends();
    return TEST_RESULT();
}
