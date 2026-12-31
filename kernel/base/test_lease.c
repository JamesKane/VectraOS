// SPDX-License-Identifier: BSD-2-Clause
// The lease operations 67 to 72 through the system calls against the host
// machine (kernel §3.7, §4.4): every status, the states, the notices.
#include <kbase/debug.h>
#include <kbase/frame.h>
#include <kbase/ipc.h>
#include <kbase/lease.h>
#include <kbase/random.h>
#include <kbase/signal.h>
#include <kbase/syscall.h>
#include <kbase/waitset.h>
#include <kbase/window.h>
#include <rt/test.h>

#include "host/kbase/machine.inc"

#define MIB (UINT64_C(1) << 20)
#define MS UINT64_C(1000000)
#define LOW 5
#define HIGH 6
#define BUFFERS 16
#define ALL_DOMAIN                                                                                 \
    (VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL | VX_R_DOMAIN_MAP |                \
     VX_R_DOMAIN_SPAWN)

static struct domain *first;
static struct thread *boss; // runs whenever nothing above it can
static uint64_t own_domain, buffers;

#define OUT(i) (buffers + (i) * PAGE_SIZE)
#define IN(i) (OUT(i) + 1024)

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

static uint32_t again(void)
{
    struct thread *t = sched_current();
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

static uint32_t sys(uint64_t number, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                    uint64_t a4, uint64_t a5)
{
    struct thread *t = sched_current();
    uint64_t in[7] = {number, a0, a1, a2, a3, a4, a5};
    memcpy(t->regs.r, in, sizeof in);
    t->regs.r[7] = 999;
    return again();
}

#define SYS6(op, a, b, c, d, e, f, ...) sys(VX_OP_##op, a, b, c, d, e, f)
#define CALL(op, ...) SYS6(op, __VA_ARGS__, 0, 0, 0, 0, 0, 0)
#define RESULT (sched_current()->regs.r[8])
#define RESULT2 (sched_current()->regs.r[9])
#define RESULT3 (sched_current()->regs.r[10])
#define RESULT4 (sched_current()->regs.r[11])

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
    lease_reset();
    window_reset();
    bindings_reset();
    sync_register();
    sched_init(cores);
    host_core = 0;
    host_now = MS;
    CHECK(domain_first(48 * MIB, &first) == VX_OK);
    boss = spawn(first, LOW);
    CHECK(sched_start(boss) && sched_next() == boss);
    CHECK(object_hold(&first->object));
    CHECK(handle_install(&first->handles, &first->object, ALL_DOMAIN, &own_domain) == VX_OK);
    CHECK(CALL(mem_create, 0, 0, BUFFERS) == VX_OK);
    uint64_t memory = RESULT;
    CHECK(CALL(map, own_domain, memory, 0, BUFFERS * PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE) ==
          VX_OK);
    buffers = RESULT;
}

static uint64_t weaker(uint64_t handle, uint64_t rights)
{
    CHECK(CALL(copy, handle, rights) == VX_OK);
    return RESULT;
}

static void close_handle(uint64_t h)
{
    CHECK(CALL(close, h) == VX_OK);
    settle();
}

// The spec and its lists, in user memory.
static uint64_t put(unsigned buffer, const void *from, size_t n)
{
    CHECK(space_copy_out(&first->space, OUT(buffer), from, n) == VX_OK);
    return OUT(buffer);
}

struct want {
    struct vx_range mmio;
    struct vx_ports ports;
    uint32_t line, vectors, traps, flags;
    struct vx_dma_identity identity;
    bool none; // no lists at all
};

static const struct want base = {.mmio = {0x1000, 0x2000},
                                 .ports = {0x60, 8, 0},
                                 .line = 33,
                                 .vectors = 4,
                                 .traps = 3,
                                 .identity = {.type = 1, .requester = 0x100}};

static uint32_t derive_with(uint64_t parent, const struct want *w, uint32_t reserved,
                            uint32_t count)
{
    struct vx_lease_spec spec = {
        .vectors = w->vectors, .traps = w->traps, .flags = w->flags, .reserved = reserved};
    if (!w->none) {
        spec.mmio = put(1, &w->mmio, sizeof w->mmio);
        spec.ports = put(2, &w->ports, sizeof w->ports);
        spec.lines = put(3, &w->line, sizeof w->line);
        spec.identities = put(4, &w->identity, sizeof w->identity);
        spec.mmio_count = spec.port_count = spec.line_count = spec.identity_count = count;
    }
    return CALL(lease_derive, parent, put(0, &spec, sizeof spec));
}

static uint32_t derive(uint64_t parent, const struct want *w)
{
    return derive_with(parent, w, 0, 1);
}

static uint64_t derived(uint64_t parent, const struct want *w)
{
    CHECK(derive(parent, w) == VX_OK);
    return RESULT;
}

static uint64_t root_lease(void)
{
    CHECK(CALL(lease_root, 0) == VX_OK);
    return RESULT;
}

static uint64_t state(uint64_t lease)
{
    CHECK(CALL(lease_state, lease) == VX_OK);
    return RESULT;
}

static uint64_t new_signal(void)
{
    CHECK(CALL(signal_create, 0) == VX_OK);
    return RESULT;
}

static uint64_t taken(uint64_t signal)
{
    settle();
    uint32_t status = CALL(signal_wait, signal, UINT64_MAX, 1, 0);
    CHECK(status == VX_OK || status == VX_WOULD_BLOCK);
    return status == VX_OK ? RESULT : 0;
}

static void test_root(void)
{
    boot(1);
    lease_platform(0x12345000);
    uint64_t a = root_lease();
    CHECK(RESULT2 == 0x12345000);
    uint64_t b = root_lease();
    CHECK(CALL(lease_end, a, 0) == VX_NO_RIGHTS); // it is not ended
    close_handle(a);
    close_handle(b);
    CHECK(state(root_lease()) == 0); // and outlives its handles
    first->authorities &= ~VX_AUTH_HARDWARE;
    CHECK(CALL(lease_root, 0) == VX_NO_RIGHTS);
}

static void test_derive(void)
{
    boot(1);
    uint64_t top = root_lease(), a = derived(top, &base);
    struct want w = base;
    uint64_t b = derived(a, &w);
    CHECK(state(b) == 0);
    CHECK(CALL(info, a) == VX_OK && RESULT == VX_KIND_LEASE);

    // Outside the parent, each list in turn.
    w = base, w.mmio = (struct vx_range){0x2000, 0x2000};
    CHECK(derive(a, &w) == VX_INVALID);
    w = base, w.mmio = (struct vx_range){0x1000, 0};
    CHECK(derive(a, &w) == VX_INVALID);
    w = base, w.mmio = (struct vx_range){UINT64_MAX, 2};
    CHECK(derive(top, &w) == VX_INVALID);
    w = base, w.ports = (struct vx_ports){0x60, 9, 0};
    CHECK(derive(a, &w) == VX_INVALID);
    w = base, w.ports = (struct vx_ports){0xFFFF, 2, 0};
    CHECK(derive(top, &w) == VX_INVALID);
    w = base, w.line = 34;
    CHECK(derive(a, &w) == VX_INVALID);
    w = base, w.identity.requester = 0x101;
    CHECK(derive(a, &w) == VX_INVALID);
    w = base, w.identity.type = 4;
    CHECK(derive(top, &w) == VX_INVALID);
    w = base, w.traps = 4;
    CHECK(derive(a, &w) == VX_INVALID);
    w = base, w.flags = VX_LEASE_TRACE;
    CHECK(derive(a, &w) == VX_INVALID);
    w = base, w.flags = 4;
    CHECK(derive(top, &w) == VX_INVALID);
    CHECK(derive_with(top, &base, 1, 1) == VX_INVALID);
    CHECK(derive_with(top, &base, 0, VX_LEASE_LIST_MAX + 1) == VX_INVALID);
    CHECK(CALL(lease_derive, top, 0) == VX_INVALID);

    // Vectors come out of the parent's and go back.
    w = base, w.vectors = 5;
    CHECK(derive(a, &w) == VX_LIMIT);
    CHECK(derive(a, &base) == VX_LIMIT); // b has all four
    CHECK(CALL(lease_end, b, 1) == VX_OK);
    close_handle(derived(a, &base));
    settle();
    CHECK(state(derived(a, &base)) == 0);

    // Nesting.
    w = base, w.none = true, w.vectors = 0;
    uint64_t at = top;
    for (unsigned i = 1; i < LEASE_DEPTH_MAX; i++)
        at = derived(at, &w);
    CHECK(derive(at, &w) == VX_LIMIT);
    CHECK(derive(weaker(top, VX_R_INSPECT), &w) == VX_NO_RIGHTS);
}

static void test_end(void)
{
    boot(1);
    uint64_t top = root_lease(), a = derived(top, &base), b = derived(a, &base);
    uint64_t quiesce = new_signal(), clear = new_signal();
    CHECK(CALL(lease_notify, a, quiesce, 1, 0) == VX_OK);
    CHECK(CALL(lease_notify, a, clear, 0, 2) == VX_OK);
    CHECK(CALL(lease_notify, b, clear, 0, 4) == VX_OK);
    CHECK(CALL(lease_done, a) == VX_INVALID); // nothing asked it to
    CHECK(CALL(lease_end, a, 2) == VX_INVALID);

    uint64_t below = new_signal();
    CHECK(CALL(lease_notify, b, below, 32, 0) == VX_OK);
    CHECK(CALL(lease_end, a, 0) == VX_BUSY);
    CHECK(derive(b, &base) == VX_REVOKED); // before it has even been told
    settle();
    CHECK(state(a) == 1 && state(b) == 1);
    CHECK(taken(quiesce) == 1 && taken(clear) == 0 && taken(below) == 32);
    CHECK(derive(a, &base) == VX_REVOKED);

    CHECK(CALL(lease_done, a) == VX_OK);
    CHECK(state(a) == 2 && state(b) == 2);
    CHECK(taken(clear) == 6 && taken(quiesce) == 0);
    CHECK(CALL(lease_end, a, 0) == VX_OK && CALL(lease_done, a) == VX_OK);
    CHECK(derive(b, &base) == VX_REVOKED);
    CHECK(state(derived(top, &base)) == 0); // its vectors are back

    // Bound late: raised at once.
    CHECK(CALL(lease_notify, a, quiesce, 8, 16) == VX_OK);
    CHECK(taken(quiesce) == 24);
}

static void test_second_end_and_gone(void)
{
    boot(1);
    uint64_t top = root_lease(), a = derived(top, &base);
    CHECK(CALL(lease_end, a, 0) == VX_BUSY);
    CHECK(CALL(lease_end, a, 0) == VX_OK && state(a) == 2);
    uint64_t b = derived(top, &base);
    CHECK(CALL(lease_end, b, 1) == VX_OK && state(b) == 2);
}

// The last handle severs, and many leases take more than one step.
static void test_close_severs(void)
{
    boot(1);
    uint64_t top = root_lease(), a = derived(top, &base), signal = new_signal();
    struct want w = base;
    w.vectors = 0;
    uint64_t child[20];
    for (unsigned i = 0; i < 20; i++)
        child[i] = derived(a, &w);
    CHECK(CALL(lease_notify, child[19], signal, 0, 1) == VX_OK);
    uint64_t other = derived(top, &base);
    CHECK(CALL(lease_end, other, 1) == VX_OK);
    close_handle(a);
    settle();
    CHECK(state(child[0]) == 2 && state(child[19]) == 2 && taken(signal) == 1);
    close_handle(child[0]);
    settle();

    // And an end of many restarts until all are clear.
    uint64_t b = derived(top, &base);
    for (unsigned i = 0; i < 5; i++)
        child[i] = derived(b, &w);
    CHECK(CALL(lease_end, b, 1) == VX_OK);
    CHECK(state(child[4]) == 2);
}

static void test_notify_limit(void)
{
    boot(1);
    uint64_t a = derived(root_lease(), &base), signal[VX_BINDINGS_MAX + 1];
    for (unsigned i = 0; i <= VX_BINDINGS_MAX; i++)
        signal[i] = new_signal();
    for (unsigned i = 0; i < VX_BINDINGS_MAX; i++)
        CHECK(CALL(lease_notify, a, signal[i], i % 2, !(i % 2)) == VX_OK);
    uint64_t last = signal[VX_BINDINGS_MAX];
    CHECK(CALL(lease_notify, a, last, 1, 1) == VX_LIMIT);
    CHECK(CALL(lease_notify, a, signal[0], 1, 1) == VX_OK); // its own, replaced
    CHECK(CALL(lease_notify, a, signal[0], 0, 0) == VX_OK);
    CHECK(CALL(lease_notify, a, last, 1, 1) == VX_OK);
    CHECK(CALL(lease_notify, a, weaker(last, VX_R_SIGNAL_WAIT), 1, 0) == VX_NO_RIGHTS);
}

int main(void)
{
    test_root();
    test_derive();
    test_end();
    test_second_end_and_gone();
    test_close_severs();
    test_notify_limit();
    return TEST_RESULT();
}
