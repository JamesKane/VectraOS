// SPDX-License-Identifier: BSD-2-Clause
// The calls as a whole (M01-1 §7): the check order of every operation from the
// same table the kernel uses, each status M1 can answer, hostile arguments, and
// a kill inside each call that runs in steps (M01-2 §7).
#include <kbase/heartbeat.h>
#include <kbase/counter.h>
#include <kbase/debug.h>
#include <kbase/ipc.h>
#include <kbase/random.h>
#include <kbase/signal.h>
#include <kbase/syscall.h>
#include <kbase/waitset.h>
#include <rt/test.h>
#include <stdio.h>

#include "host/kbase/machine.inc"

#define MIB (UINT64_C(1) << 20)

#define STATUSES (VX_BUDGET + 1)

static struct domain *first;

enum form : uint8_t { NO_ARG, HANDLE, OPTIONAL };

struct arg {
    enum form form;
    bool any;
    uint16_t kind[2];
    uint32_t right[2];
};

#define VX_R_0 0u
#define NONE {NO_ARG, false, {0}, {0}}
#define ANY(r)                                                                                     \
    {                                                                                              \
        HANDLE, true, {0},                                                                         \
        {                                                                                          \
            VX_R_##r                                                                               \
        }                                                                                          \
    }
#define H1(k, r)                                                                                   \
    {                                                                                              \
        HANDLE, false, {VX_KIND_##k},                                                              \
        {                                                                                          \
            VX_R_##r                                                                               \
        }                                                                                          \
    }
#define H2(k, r, k2, r2)                                                                           \
    {                                                                                              \
        HANDLE, false, {VX_KIND_##k, VX_KIND_##k2},                                                \
        {                                                                                          \
            VX_R_##r, VX_R_##r2                                                                    \
        }                                                                                          \
    }
#define O1(k, r)                                                                                   \
    {                                                                                              \
        OPTIONAL, false, {VX_KIND_##k},                                                            \
        {                                                                                          \
            VX_R_##r                                                                               \
        }                                                                                          \
    }
#define O2(k, r, k2, r2)                                                                           \
    {                                                                                              \
        OPTIONAL, false, {VX_KIND_##k, VX_KIND_##k2},                                              \
        {                                                                                          \
            VX_R_##r, VX_R_##r2                                                                    \
        }                                                                                          \
    }
#define SOURCE {OPTIONAL, true, {0}, {0}}

static const struct operation {
    uint16_t number;
    const char *name;
    int milestone;
    struct arg arg[3];
} operations[] = {
#define VX_OP(number, name, milestone, a0, a1, a2) {number, #name, milestone, {a0, a1, a2}},
#include <abi/abi.def>
#undef VX_OP
};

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
    host_now = 1000000;
    CHECK(domain_first(32 * MIB, &first) == VX_OK);
}

static struct thread *spawn(struct domain *d)
{
    struct sched *s;
    struct thread *t;
    CHECK(sched_new(d->account, VX_SCHED_TIMESHARE, 5, 2000, 0, 0, &s) == VX_OK);
    CHECK(thread_new(d, s, USER_BASE, USER_BASE + MIB, 0, 0, &t) == VX_OK);
    object_drop(&s->object);
    return t;
}

static void settle(void)
{
    for (int i = 0; i < 100000 && object_work(8, 1); i++) {
    }
}

// Sets up the registers of the current thread for a call.
static struct thread *prepare(uint64_t number, const uint64_t a[6])
{
    struct thread *t = sched_current();
    CHECK(t != nullptr);
    t->regs.r[0] = number;
    memcpy(&t->regs.r[1], a, 6 * sizeof *a);
    t->regs.r[7] = 999;
    t->regs.r[12] = 0;
    return t;
}

#define BLOCKED UINT32_MAX

// Runs the call to its end, or until it blocks: the status.
static uint32_t finish(struct thread *t)
{
    for (int i = 0; i < 100000; i++) {
        unsigned before = (unsigned)t->regs.r[12];
        syscall();
        if (atomic_load(&t->state) == THREAD_BLOCKED)
            return BLOCKED;
        if (t->regs.r[12] == before)
            break;
    }
    return (uint32_t)t->regs.r[7];
}

static uint32_t call(uint64_t number, const uint64_t a[6])
{
    return finish(prepare(number, a));
}

#define ARGS(...) ((const uint64_t[6]){__VA_ARGS__})
#define RESULT (sched_current()->regs.r[8])

static uint64_t install(struct domain *d, struct object *o, uint32_t rights)
{
    uint64_t value = 0;
    CHECK(object_hold(o));
    CHECK(handle_install(&d->handles, o, rights, &value) == VX_OK);
    return value;
}

// ---- one good handle of every kind, in the calling domain ----

static struct object *thing[VX_KIND_COUNT];
static uint64_t good[VX_KIND_COUNT];
static struct thread *caller;

static void objects(void)
{
    boot();
    caller = spawn(first);
    CHECK(sched_start(caller) && sched_next() == caller);
    struct memory *m;
    CHECK(memory_new(first->account, 8, VX_MEM_EXEC | VX_MEM_RESIZABLE, 8, &m) == VX_OK);
    struct sched *s;
    CHECK(sched_new(first->account, VX_SCHED_TIMESHARE, 5, 2000, 0, 0, &s) == VX_OK);
    struct thread *t = spawn(first);
    thing[VX_KIND_DOMAIN] = &first->object;
    thing[VX_KIND_THREAD] = &t->object;
    thing[VX_KIND_SCHED] = &s->object;
    thing[VX_KIND_MEMORY] = &m->object;
    struct signal *signal;
    struct doorbell *bell;
    struct waitset *set;
    CHECK(signal_new(first->account, &signal) == VX_OK);
    CHECK(doorbell_new(first->account, signal, 1, 2, &bell) == VX_OK);
    CHECK(waitset_new(first->account, &set) == VX_OK);
    thing[VX_KIND_SIGNAL] = &signal->object;
    thing[VX_KIND_DOORBELL] = &bell->object;
    thing[VX_KIND_WAITSET] = &set->object;
    struct counter *counter;
    CHECK(counter_new(first->account, 0, &counter) == VX_OK);
    thing[VX_KIND_COUNTER] = &counter->object;
    struct endpoint *endpoint;
    CHECK(endpoint_new(first->account, &endpoint) == VX_OK);
    thing[VX_KIND_ENDPOINT] = &endpoint->object;
    struct stop *stop;
    CHECK(debug_stop_new(first->account, spawn(first), &stop) == VX_OK);
    thing[VX_KIND_STOP] = &stop->object;
    for (unsigned k = 0; k < VX_KIND_COUNT; k++) {
        if (thing[k])
            good[k] = install(first, thing[k], UINT32_MAX);
    }
}

static bool exists(unsigned kind)
{
    return kind < VX_KIND_COUNT && good[kind];
}

// M1's operations, and those of M2 that are built.
static bool built(const struct operation *op)
{
    return op->milestone == 1 ||
           (op->number >= VX_OP_addr_wait && op->number <= VX_OP_doorbell_ring) ||
           (op->number >= VX_OP_waitset_create && op->number <= VX_OP_waitset_wait) ||
           (op->number >= VX_OP_counter_create && op->number <= VX_OP_counter_page) ||
           op->number == VX_OP_pressure_bind || op->number == VX_OP_log_watch ||
           op->number == VX_OP_thread_cancel || op->number == VX_OP_fault_bind ||
           op->number == VX_OP_domain_watch || op->number == VX_OP_heartbeat ||
           (op->number >= VX_OP_debug_stop && op->number <= VX_OP_debug_write);
}

// A dead object of the kind, holding one ref.
static struct object *ended(unsigned kind)
{
    struct memory *m;
    struct sched *s;
    struct signal *signal;
    struct doorbell *bell;
    struct waitset *set;
    struct counter *counter;
    struct endpoint *endpoint;
    struct stop *stop;
    struct object *o = nullptr;
    switch (kind) {
    case VX_KIND_MEMORY:
        CHECK(memory_new(first->account, 1, VX_MEM_EXEC, 0, &m) == VX_OK);
        o = &m->object;
        break;
    case VX_KIND_SCHED:
        CHECK(sched_new(first->account, VX_SCHED_TIMESHARE, 1, 2000, 0, 0, &s) == VX_OK);
        o = &s->object;
        break;
    case VX_KIND_SIGNAL:
        CHECK(signal_new(first->account, &signal) == VX_OK);
        o = &signal->object;
        break;
    case VX_KIND_DOORBELL:
        CHECK(doorbell_new(first->account, (struct signal *)thing[VX_KIND_SIGNAL], 1, 2, &bell) ==
              VX_OK);
        o = &bell->object;
        break;
    case VX_KIND_COUNTER:
        CHECK(counter_new(first->account, 0, &counter) == VX_OK);
        o = &counter->object;
        break;
    case VX_KIND_WAITSET:
        CHECK(waitset_new(first->account, &set) == VX_OK);
        o = &set->object;
        break;
    case VX_KIND_ENDPOINT:
        CHECK(endpoint_new(first->account, &endpoint) == VX_OK);
        o = &endpoint->object;
        break;
    case VX_KIND_STOP:
        CHECK(debug_stop_new(first->account, spawn(first), &stop) == VX_OK);
        o = &stop->object;
        break;
    }
    return o;
}

// The check order, steps 2 and 3, for every handle of every operation built.
static void test_table(void)
{
    objects();
    unsigned operations_checked = 0, handles_checked = 0;
    for (size_t n = 0; n < sizeof operations / sizeof *operations; n++) {
        const struct operation *op = &operations[n];
        if (!built(op))
            continue;
        operations_checked++;
        uint64_t a[6] = {0};
        unsigned kind[3] = {0};
        for (int i = 0; i < 3; i++) {
            const struct arg *g = &op->arg[i];
            if (g->form != HANDLE)
                continue;
            kind[i] = g->any ? VX_KIND_MEMORY : g->kind[0];
            CHECK(exists(kind[i]));
            a[i] = good[kind[i]];
        }
        for (int i = 0; i < 3; i++) {
            const struct arg *g = &op->arg[i];
            if (g->form == NO_ARG)
                continue;
            // An optional one is checked when given; of a kind M1 has.
            unsigned k = g->form == HANDLE ? kind[i] : g->kind[0];
            uint64_t tried[6];
            memcpy(tried, a, sizeof a);
            tried[i] = 0x123456789;
            CHECK(call(op->number, tried) == VX_BAD_HANDLE);
            if (!exists(k))
                continue;
            handles_checked++;
            if (!g->any) {
                unsigned other = k == VX_KIND_MEMORY ? VX_KIND_SCHED : VX_KIND_MEMORY;
                tried[i] = good[other];
                CHECK(call(op->number, tried) == VX_BAD_HANDLE);
            }
            if (g->right[0]) {
                uint64_t weak = install(first, thing[k], ~g->right[0]);
                tried[i] = weak;
                CHECK(call(op->number, tried) == VX_NO_RIGHTS);
                // Every handle is looked up before any right is judged.
                for (int j = 0; j < 3; j++) {
                    if (j != i && op->arg[j].form == HANDLE) {
                        uint64_t two[6];
                        memcpy(two, tried, sizeof two);
                        two[j] = 0x123456789;
                        CHECK(call(op->number, two) == VX_BAD_HANDLE);
                    }
                }
                // A right is judged before the other arguments.
                uint64_t two[6] = {tried[0],   tried[1],   tried[2],
                                   UINT64_MAX, UINT64_MAX, UINT64_MAX};
                if (i < 3 && op->arg[0].form == HANDLE)
                    CHECK(call(op->number, two) == VX_NO_RIGHTS);
                CHECK(handle_close(&first->handles, weak) == VX_OK);
            }
            if (k != VX_KIND_DOMAIN && k != VX_KIND_THREAD) {
                struct object *gone = ended(k);
                uint64_t dead = install(first, gone, UINT32_MAX);
                object_end(gone);
                tried[i] = dead;
                // An ended object's handle can still be closed.
                CHECK(call(op->number, tried) == (op->number == VX_OP_close ? VX_OK : VX_REVOKED));
                if (op->number != VX_OP_close)
                    CHECK(handle_close(&first->handles, dead) == VX_OK);
                object_drop(gone);
                settle();
            }
            // close and attenuate change the handle they were given.
            if (op->number == VX_OP_close || op->number == VX_OP_attenuate)
                break;
        }
    }
    printf("abi: %u operations, %u handle arguments\n", operations_checked, handles_checked);
    CHECK(operations_checked >= 20 && handles_checked >= 20);
}

// Every status is reached. Each operation's own are in the tests of its kind
// (test_wait.c for the waits).
static void test_statuses(void)
{
    objects();
    bool seen[STATUSES] = {false};
#define EXPECT_STATUS(status, op, ...)                                                             \
    do {                                                                                           \
        uint32_t got = call(VX_OP_##op, ARGS(__VA_ARGS__));                                        \
        CHECK(got == (status));                                                                    \
        seen[got] = true;                                                                          \
    } while (0)
    uint64_t self = good[VX_KIND_DOMAIN], m = good[VX_KIND_MEMORY];
    EXPECT_STATUS(VX_OK, thread_self, 0);
    EXPECT_STATUS(VX_BAD_HANDLE, info, 999);
    EXPECT_STATUS(VX_INVALID, mem_create, 0, 1, 1, 0);
    EXPECT_STATUS(VX_INVALID, mem_create, 0, 0, 1, VX_MEM_CONTIGUOUS); // no stream
    EXPECT_STATUS(VX_BAD_HANDLE, trap_create, 0);
    EXPECT_STATUS(VX_UNSUPPORTED, platform_framebuffer, 0); // not yet made
    // The heartbeat is an authority, and opens the watchdog's gate.
    heartbeat_init(true, host_now);
    first->authorities &= ~VX_AUTH_HEARTBEAT;
    EXPECT_STATUS(VX_NO_RIGHTS, heartbeat, 0);
    // Past the grace, no beat having arrived.
    CHECK(heartbeat_gate(host_now + HEARTBEAT_GRACE_NS) == HEARTBEAT_REFUSED);
    first->authorities |= VX_AUTH_HEARTBEAT;
    EXPECT_STATUS(VX_OK, heartbeat, 0);
    CHECK(heartbeat_gate(host_now) == HEARTBEAT_RESTORED);
    // Committing takes the same authority.
    first->authorities &= ~VX_AUTH_HEARTBEAT;
    EXPECT_STATUS(VX_NO_RIGHTS, heartbeat, VX_HEARTBEAT_CONFIRM);
    CHECK(!boot_confirmed());
    first->authorities |= VX_AUTH_HEARTBEAT;
    EXPECT_STATUS(VX_INVALID, heartbeat, 2);
    CHECK(!boot_confirmed());
    EXPECT_STATUS(VX_OK, heartbeat, VX_HEARTBEAT_CONFIRM);
    CHECK(boot_confirmed());
    uint64_t weak = install(first, thing[VX_KIND_MEMORY], 0);
    EXPECT_STATUS(VX_NO_RIGHTS, info, weak);
    // Before the pool has been seeded.
    CHECK(space_map(&first->space, (struct memory *)thing[VX_KIND_MEMORY], 0, 1, 0, 3, 3, &weak) ==
          VX_OK);
    EXPECT_STATUS(VX_WOULD_BLOCK, random_read, weak, 8);
    uint64_t thread = good[VX_KIND_THREAD];
    EXPECT_STATUS(VX_OK, thread_start, thread);
    EXPECT_STATUS(VX_BUSY, thread_start, thread);
    EXPECT_STATUS(VX_BUDGET, mem_create, 0, 0, 1 << 20, VX_MEM_EAGER);
    uint64_t signal = good[VX_KIND_SIGNAL];
    EXPECT_STATUS(VX_TIMED_OUT, signal_wait, signal, 1, 2);
    thread_cancel(caller, false);
    EXPECT_STATUS(VX_CANCELED, signal_wait, signal, 1);
    object_end(thing[VX_KIND_MEMORY]);
    EXPECT_STATUS(VX_REVOKED, info, m);
    // Domains nest 32 deep.
    uint64_t parent = 0;
    for (int depth = 0; depth < VX_DOMAIN_DEPTH_MAX + 2; depth++) {
        uint32_t status =
            call(VX_OP_domain_create, ARGS(0, 5, (VX_DOMAIN_DEPTH_MAX + 4 - depth) * 16));
        if (status != VX_OK) {
            CHECK(status == VX_LIMIT);
            seen[status] = true;
            break;
        }
        parent = RESULT;
        // The next is made from a thread of this one.
        struct domain *d;
        {
            PINNED p = {0};
            CHECK(handle_get(&first->handles, parent, 1u << VX_KIND_DOMAIN, &p) == VX_OK);
            d = (struct domain *)p.object;
        }
        struct thread *t = spawn(d);
        CHECK(sched_start(t));
        // Round the threads of one priority until it is the new one's turn.
        for (int i = 0; i < 100 && sched_current() != t; i++) {
            sched_give_way();
            sched_next();
        }
        CHECK(sched_current() == t);
        object_drop(&t->object);
        first = d;
    }
    CHECK(self != 0);
    // With no frame left, however much the budget allows.
    objects();
    while (frame_alloc(0)) {
    }
    EXPECT_STATUS(VX_NO_MEMORY, mem_create, 0, 0, 64, VX_MEM_EAGER);
    for (unsigned s = 0; s < STATUSES; s++)
        CHECK(seen[s]);
}

// ---- hostile arguments ----

static uint64_t seed = 0x2545F4914F6CDD1D;

static uint64_t roll(void)
{
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed;
}

static uint64_t pool[64];
static unsigned pooled;

static uint64_t hostile(uint64_t mapped)
{
    const uint64_t odd[] = {0,
                            1,
                            2,
                            7,
                            16,
                            4095,
                            4096,
                            4097,
                            1u << 20,
                            UINT32_MAX,
                            UINT64_MAX,
                            UINT64_MAX - 4095,
                            USER_BASE,
                            USER_BASE + 1,
                            USER_END,
                            USER_END - 8,
                            UINT64_C(0x7FFFFFC000),
                            UINT64_C(0xFFFF800000000000),
                            UINT64_C(0xFFFFFFC000000000),
                            UINT64_C(0x8000000000000000),
                            mapped,
                            mapped + 1,
                            mapped + PAGE_SIZE - 3,
                            mapped + 4 * PAGE_SIZE - 1};
    switch (roll() % 4) {
    case 0:
        return pool[roll() % (pooled ? pooled : 1)];
    case 1:
        return odd[roll() % (sizeof odd / sizeof *odd)];
    case 2:
        return roll() % 64;
    default:
        return roll();
    }
}

static void test_hostile(void)
{
    objects();
    random_add("seed", 4, true);
    for (unsigned k = 0; k < VX_KIND_COUNT; k++) {
        if (good[k])
            pool[pooled++] = good[k];
    }
    uint64_t mapped = 0;
    CHECK(space_map(&first->space, (struct memory *)thing[VX_KIND_MEMORY], 0, 4, 0, 3, 3,
                    &mapped) == VX_OK);
    unsigned done[STATUSES] = {0}, blocks = 0;
    for (int i = 0; i < 100000; i++) {
        if (!sched_current()) {
            host_now += 100000000;
            sched_timer();
            sched_next();
            settle();
            if (!sched_current())
                break;
        }
        uint64_t number = roll() % 16 ? 1 + roll() % 45 : roll() % (VX_OP_END + 4);
        if (number >= 58 && number < VX_OP_END && roll() % 2)
            number = 1 + roll() % 45;
        // These end the caller: the run goes on without them.
        if (number == VX_OP_thread_exit || number == VX_OP_domain_exit ||
            number == VX_OP_domain_kill)
            continue;
        uint64_t a[6];
        for (int k = 0; k < 6; k++)
            a[k] = hostile(mapped);
        for (int k = 0; k < 3; k++) {
            if (roll() % 2)
                a[k] = pool[roll() % pooled];
        }
        struct thread *t = sched_current();
        uint32_t status = call(number, a);
        if (status == BLOCKED) {
            // Every wait these calls make can be canceled.
            blocks++;
            thread_cancel(t, false);
            sched_next();
            continue;
        }
        CHECK(status < STATUSES);
        if (status >= STATUSES)
            break;
        done[status]++;
        if (status == VX_OK && sched_current() && roll() % 2) {
            pool[pooled < 64 ? pooled++ : roll() % 64] = RESULT;
        }
        if (i % 1000 == 999)
            settle();
    }
    printf("abi: hostile calls: %u ok, %u bad handle, %u invalid, %u no rights\n", done[VX_OK],
           done[VX_BAD_HANDLE], done[VX_INVALID], done[VX_NO_RIGHTS]);
    CHECK(done[VX_OK] > 1000 && done[VX_INVALID] > 1000);
    printf("abi: hostile calls: %u blocked\n", blocks);
    CHECK(host_tlb_sound());
    domain_kill(first, VX_CAUSE_KILLED, 0);
    sched_next();
    settle();
    CHECK(domain_is_dead(first));
}

// ---- a kill inside a call that runs in steps ----

enum restarting { CREATE, UNMAP, PROTECT, SHRINK, GROW, RESTARTING };

static void killed_in(enum restarting which)
{
    boot();
    struct domain *d;
    CHECK(domain_new(first, 0, 5, 16 * MIB, &d) == VX_OK);
    struct thread *t = spawn(d);
    CHECK(sched_start(t) && sched_next() == t);
    struct memory *m;
    CHECK(memory_new(first->account, 0, VX_MEM_RESIZABLE, 2000, &m) == VX_OK);
    struct resize r = {0};
    bool whole = false;
    uint64_t old, va;
    while (!whole)
        CHECK(space_resize(m, 1000, &r, &whole, &old) == VX_OK);
    CHECK(space_map(&d->space, m, 0, 1000, 0, 3, 3, &va) == VX_OK);
    for (int i = 0; i < 1000; i++)
        CHECK(space_fault(&d->space, va + (uint64_t)i * PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE);
    uint64_t self = install(d, &d->object, UINT32_MAX), handle = install(d, &m->object, UINT32_MAX);
    uint64_t used = account_used(d->account);

    uint64_t a[6] = {0}, number = 0;
    switch (which) {
    case CREATE:
        number = VX_OP_mem_create;
        a[2] = 600, a[3] = VX_MEM_EAGER;
        break;
    case UNMAP:
    case PROTECT:
        number = which == UNMAP ? VX_OP_unmap : VX_OP_protect;
        a[0] = self, a[1] = va, a[2] = 1000 * PAGE_SIZE, a[3] = VX_MAP_READ;
        break;
    case SHRINK:
    case GROW:
        number = VX_OP_mem_resize;
        a[0] = handle, a[1] = which == SHRINK ? 3 : 2000;
        break;
    case RESTARTING:
        break;
    }
    prepare(number, a);
    syscall();
    CHECK(t->regs.r[12] == 1); // part done: it runs again
    thread_kill(t);
    syscall(); // a marked thread does nothing more
    CHECK(sched_next() == nullptr);
    CHECK(atomic_load(&t->state) == THREAD_EXITED);
    CHECK(t->op.number == 0);
    settle();
    CHECK(account_used(d->account) <= used);
    CHECK(!m->operation || !m->abandoned);
    CHECK(!m->operation);
    if (which == SHRINK)
        CHECK(m->pages == 3);
    CHECK(host_tlb_sound());
    object_drop(&t->object);
    domain_kill(d, VX_CAUSE_KILLED, 0);
    settle();
    CHECK(domain_is_dead(d));
    object_drop(&d->object);
    object_drop(&m->object);
    settle();
}

// A killed thread ends though it would never be picked.
static void test_kill_under_load(void)
{
    boot();
    struct thread *low = spawn(first), *high = spawn(first);
    sched_configure(atomic_load(&low->sched), 1, 2000, 0, 0);
    CHECK(sched_start(high) && sched_start(low) && sched_next() == high);
    thread_kill(low);
    CHECK(atomic_load(&low->state) == THREAD_EXITED);
    CHECK(sched_next() == high);
    object_drop(&low->object);
    object_drop(&high->object);
}

int main(void)
{
    test_statuses(); // first: it needs the random pool unseeded
    test_table();
    test_hostile();
    for (int which = CREATE; which < RESTARTING; which++)
        killed_in(which);
    test_kill_under_load();
    return TEST_RESULT();
}
