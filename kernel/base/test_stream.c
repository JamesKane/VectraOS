// SPDX-License-Identifier: BSD-2-Clause
// Streams through the system calls (M04-2 §4): identities, attach and detach,
// and that no frame is let go while the unit can still reach it. The unit is a
// mock whose sync can be held back or never come.
#include <kbase/debug.h>
#include <kbase/frame.h>
#include <kbase/ipc.h>
#include <kbase/lease.h>
#include <kbase/iommu.h>
#include <kbase/random.h>
#include <kbase/signal.h>
#include <kbase/syscall.h>
#include <kbase/waitset.h>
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

// ---- the mock unit ----

#define MOCK_PAGES 2048
#define MOCK_DOMAINS 8
#define MOCK_SIDS 16

struct mock_domain {
    bool used;
    uint64_t pa[MOCK_PAGES]; // by device page
    uint32_t flags[MOCK_PAGES];
    uint64_t seen[MOCK_PAGES]; // what the unit may still have in its TLB
};
static struct mock_domain mock_domains[MOCK_DOMAINS];
static struct mock_domain *mock_sid[MOCK_SIDS];
static uint64_t mock_queued, mock_done;
static bool mock_hold, mock_dead, mock_full;

static void mock_complete(void)
{
    mock_done = mock_queued;
    for (unsigned d = 0; d < MOCK_DOMAINS; d++)
        memcpy(mock_domains[d].seen, mock_domains[d].pa, sizeof mock_domains[d].pa);
}

static void mock_reset(void)
{
    memset(mock_domains, 0, sizeof mock_domains);
    memset(mock_sid, 0, sizeof mock_sid);
    mock_queued = mock_done = 0;
    mock_hold = mock_dead = mock_full = false;
}

static uint32_t mock_domain_new(void *, struct account *, void **out)
{
    for (unsigned i = 0; i < MOCK_DOMAINS; i++) {
        if (!mock_domains[i].used) {
            memset(&mock_domains[i], 0, sizeof mock_domains[i]);
            mock_domains[i].used = true;
            *out = &mock_domains[i];
            return VX_OK;
        }
    }
    return VX_LIMIT;
}

static void mock_domain_free(void *, void *domain)
{
    for (unsigned i = 0; i < MOCK_SIDS; i++)
        CHECK(mock_sid[i] != domain); // nothing points at it
    ((struct mock_domain *)domain)->used = false;
}

static uint32_t mock_map(void *, void *domain, uint64_t iova, const uint64_t *pa, uint32_t n,
                         uint32_t flags)
{
    struct mock_domain *d = domain;
    for (uint32_t i = 0; i < n; i++) {
        uint64_t at = iova / PAGE_SIZE + i;
        CHECK(at < MOCK_PAGES && !d->pa[at] && !d->seen[at]); // no address is reused early
        d->pa[at] = d->seen[at] = pa[i];
        d->flags[at] = flags;
    }
    return VX_OK;
}

static bool mock_reserve(void *, uint32_t)
{
    return !mock_full;
}

static void mock_unmap(void *, void *domain, uint64_t iova, uint32_t n)
{
    struct mock_domain *d = domain;
    for (uint32_t i = 0; i < n; i++)
        d->pa[iova / PAGE_SIZE + i] = 0;
}

static void mock_set(void *, uint32_t sid, void *domain)
{
    mock_sid[sid] = domain;
}

static void mock_invalidate(void *, void *) {}

static uint64_t mock_flush(void *)
{
    ++mock_queued;
    if (!mock_hold && !mock_dead)
        mock_complete();
    return mock_queued;
}

static enum iommu_sync mock_flushed(void *, uint64_t seq)
{
    if (mock_dead)
        return IOMMU_WEDGED;
    return mock_done >= seq ? IOMMU_DONE : IOMMU_PENDING;
}

static const struct iommu_ops mock_ops = {
    .domain_new = mock_domain_new,
    .domain_free = mock_domain_free,
    .map = mock_map,
    .reserve = mock_reserve,
    .unmap = mock_unmap,
    .set = mock_set,
    .invalidate = mock_invalidate,
    .flush = mock_flush,
    .flushed = mock_flushed,
};

// Whatever the unit can reach is pinned: no such frame can be given out again.
static void check_reach(void)
{
    for (unsigned s = 0; s < MOCK_SIDS; s++) {
        const struct mock_domain *d = mock_sid[s];
        for (unsigned i = 0; d && i < MOCK_PAGES; i++) {
            if (d->pa[i])
                CHECK(atomic_load(&frame_of(d->pa[i])->pins));
            if (d->seen[i])
                CHECK(atomic_load(&frame_of(d->seen[i])->pins));
        }
    }
}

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
    iommu_reset();
    mock_reset();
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

#define RW (VX_MAP_READ | VX_MAP_WRITE)
#define ADDRESS OUT(2) // the identity
#define SEGMENTS OUT(3)

static uint64_t top;
static struct iommu_unit *unit;

static void start(void)
{
    boot(1);
    CHECK(iommu_add_unit(&mock_ops, nullptr, true, true, 48, &unit) == VX_OK);
    // Segment 0: requesters 0 to 7 are behind the unit, the rest behind nothing.
    CHECK(iommu_route_pci(0, 8, unit, 0) == VX_OK);
    CHECK(CALL(lease_root, 0) == VX_OK);
    top = RESULT;
}

static uint32_t exclude(uint64_t base, uint64_t length, unsigned n)
{
    struct vx_range r = {base, length};
    CHECK(space_copy_out(&first->space, OUT(1), &r, sizeof r) == VX_OK);
    return CALL(stream_exclude, top, 0, OUT(1), n);
}

static uint32_t create(uint64_t lease, uint32_t requester)
{
    struct vx_dma_identity id = {.type = 1, .requester = requester};
    CHECK(space_copy_out(&first->space, ADDRESS, &id, sizeof id) == VX_OK);
    return CALL(stream_create, lease, ADDRESS);
}

static uint64_t stream(uint64_t lease, uint32_t requester)
{
    CHECK(create(lease, requester) == VX_OK);
    return RESULT;
}

static uint64_t lease_of_requester(uint32_t requester)
{
    struct vx_dma_identity id = {.type = 1, .requester = requester};
    struct vx_lease_spec spec = {.identities = OUT(1), .identity_count = 1};
    CHECK(space_copy_out(&first->space, OUT(1), &id, sizeof id) == VX_OK);
    CHECK(space_copy_out(&first->space, OUT(0), &spec, sizeof spec) == VX_OK);
    CHECK(CALL(lease_derive, top, OUT(0)) == VX_OK);
    return RESULT;
}

static uint64_t memory(uint64_t pages, uint32_t flags, uint64_t max)
{
    CHECK(CALL(mem_create, 0, 0, pages, flags, max) == VX_OK);
    return RESULT;
}

static struct vx_segment segment(unsigned i)
{
    struct vx_segment g;
    CHECK(space_copy_in(&first->space, &g, SEGMENTS + i * sizeof g, sizeof g) == VX_OK);
    return g;
}

static uint32_t attach(uint64_t s, uint64_t m, uint64_t pages, unsigned direction)
{
    uint32_t status = CALL(stream_attach, s, m, 0, pages, direction, SEGMENTS);
    check_reach();
    return status;
}

static struct memory *object_of(uint64_t handle)
{
    struct pinned p = {};
    CHECK(handle_get(&first->handles, handle, 1u << VX_KIND_MEMORY, &p) == VX_OK);
    struct memory *m = (struct memory *)p.object;
    handle_release(&p); // the handle keeps it
    return m;
}

static unsigned pins_of(uint64_t m, uint64_t n)
{
    struct memory *memory = object_of(m);
    LOCKED(&memory->lock);
    uint64_t pa;
    CHECK(memory_page(memory, n, false, &pa) == VX_OK && pa);
    return atomic_load(&frame_of(pa)->pins);
}

static void test_identities(void)
{
    start();
    CHECK(create(top, 1) == VX_UNSUPPORTED); // the segment is not declared
    CHECK(exclude(0, 0, 1) == VX_INVALID);
    CHECK(exclude(0x100000, 0x10000, 1) == VX_OK);
    CHECK(exclude(0x100000, 0x10000, 0) == VX_BUSY);
    uint64_t a = lease_of_requester(1);
    CHECK(create(a, 2) == VX_NO_RIGHTS);
    uint64_t s = stream(a, 1);
    CHECK(mock_sid[1]);
    CHECK(create(a, 1) == VX_BUSY);
    CHECK(CALL(info, s) == VX_OK && RESULT3 == 3 && RESULT4 == 0);
    uint64_t u = stream(top, 100); // nothing in front
    CHECK(CALL(info, u) == VX_OK && RESULT3 == 2 && RESULT4 == UINT64_MAX);
    CHECK(CALL(destroy, s) == VX_OK);
    CHECK(!mock_sid[1]);
    stream(a, 1); // free again
}

static void test_attach(void)
{
    start();
    CHECK(exclude(0x100000, 0x3000, 1) == VX_OK);
    uint64_t s = stream(top, 1), m = memory(200, 0, 0);
    CHECK(CALL(stream_attach, s, weaker(m, VX_R_MEMORY_MAP_READ), 0, 4, 3, SEGMENTS) ==
          VX_NO_RIGHTS);
    CHECK(attach(s, m, 0, 3) == VX_INVALID);
    CHECK(attach(s, m, 201, 3) == VX_INVALID);
    CHECK(attach(s, m, 4, 4) == VX_INVALID);
    CHECK(attach(s, m, 200, 1) == VX_OK && RESULT == 1); // in several steps
    struct vx_segment g = segment(0);
    CHECK(g.length == 200 * PAGE_SIZE && g.address >= 0x103000); // past the window
    CHECK(pins_of(m, 0) == 1 && pins_of(m, 199) == 1);
    CHECK(!mock_sid[1]->flags[g.address / PAGE_SIZE]); // the device reads only
    CHECK(attach(s, m, 4, 3) == VX_OK);
    struct vx_segment h = segment(0);
    CHECK(h.address >= g.address + g.length + PAGE_SIZE); // a guard between
    CHECK(mock_sid[1]->flags[h.address / PAGE_SIZE] == IOMMU_WRITE);
    CHECK(pins_of(m, 0) == 2);

    CHECK(CALL(stream_detach, s, g.address, 199) == VX_INVALID);
    CHECK(CALL(stream_detach, s, g.address, 200) == VX_OK);
    check_reach();
    CHECK(pins_of(m, 0) == 1 && pins_of(m, 199) == 0);
    CHECK(CALL(stream_detach, s, g.address, 200) == VX_INVALID);
    CHECK(attach(s, m, 4, 3) == VX_OK && segment(0).address == g.address); // reused
    CHECK(CALL(stream_reach, s, 0, UINT64_C(1) << 30) == VX_BUSY);
}

// The pages stay until the unit has said that the invalidation is done.
static void test_sync(void)
{
    start();
    CHECK(exclude(0, 0, 0) == VX_OK); // an empty list declares
    uint64_t s = stream(top, 1), m = memory(4, 0, 0);
    CHECK(attach(s, m, 4, 3) == VX_OK);
    struct vx_segment g = segment(0);
    mock_hold = true;
    // The call waits: drive it a while by hand.
    struct thread *t = sched_current();
    uint64_t in[7] = {VX_OP_stream_detach, s, g.address, 4};
    memcpy(t->regs.r, in, sizeof in);
    t->regs.r[7] = 999;
    for (int i = 0; i < 20; i++) {
        t->regs.r[0] = VX_OP_stream_detach;
        syscall();
        check_reach();
    }
    CHECK(t->regs.r[7] == 999 && pins_of(m, 0) == 1);
    mock_hold = false;
    mock_complete();
    CHECK(again() == VX_OK);
    CHECK(pins_of(m, 0) == 0);
}

static void test_wedged(void)
{
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    uint64_t s = stream(top, 1), m = memory(4, 0, 0);
    CHECK(attach(s, m, 4, 3) == VX_OK);
    mock_dead = true;
    CHECK(CALL(stream_detach, s, segment(0).address, 4) == VX_TIMED_OUT);
    CHECK(pins_of(m, 0) == 1);
    CHECK(create(top, 2) == VX_UNSUPPORTED);
    CHECK(CALL(destroy, s) == VX_OK);
    CHECK(pins_of(m, 0) == 1); // for ever
    CHECK(create(top, 1) == VX_BUSY);
}

static void test_memory(void)
{
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    uint64_t s = stream(top, 1), m = memory(2, VX_MEM_RESIZABLE, 8);
    CHECK(CALL(mem_resize, m, 4) == VX_OK);
    CHECK(attach(s, m, 4, 3) == VX_OK);
    CHECK(CALL(mem_resize, m, 2) == VX_BUSY);
    CHECK(CALL(mem_resize, m, 8) == VX_OK);
    CHECK(CALL(stream_detach, s, segment(0).address, 4) == VX_OK);
    CHECK(CALL(mem_resize, m, 2) == VX_OK);
    CHECK(attach(s, m, 4, 3) == VX_INVALID);
    settle();
    CHECK(pins_of(m, 0) == 0);
}

static void test_end(void)
{
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    // Severed: a translating stream unpins, an unconfined one cannot.
    uint64_t a = lease_of_requester(1), b = lease_of_requester(100);
    uint64_t s = stream(a, 1), u = stream(b, 100);
    uint64_t m = memory(4, 0, 0), n = memory(4, 0, 0);
    CHECK(attach(s, m, 4, 3) == VX_OK);
    CHECK(attach(u, n, 4, 3) == VX_OK);
    CHECK(CALL(lease_end, a, 1) == VX_OK);
    CHECK(!mock_sid[1] && pins_of(m, 0) == 0);
    CHECK(CALL(stream_reach, s, 0, PAGE_SIZE) == VX_REVOKED);
    CHECK(CALL(lease_end, b, 1) == VX_OK);
    CHECK(pins_of(n, 0) == 1);
    CHECK(create(top, 100) == VX_BUSY);
    stream(top, 1);
}

// A warm boot is refused while anything could still reach memory, and holds off
// new streams and attaches once it is not (M04-2 §4.8).
static void test_warm(void)
{
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    uint64_t u = stream(top, 100), s = stream(top, 1), m = memory(4, 0, 0);
    CHECK(iommu_warm_begin() == VX_BUSY); // an unconfined stream
    CHECK(CALL(destroy, u) == VX_OK);     // its holder's word for the device
    settle();
    CHECK(iommu_warm_begin() == VX_OK);
    CHECK(attach(s, m, 4, 3) == VX_BUSY);
    CHECK(create(top, 2) == VX_BUSY);
    iommu_warm_resume();
    CHECK(attach(s, m, 4, 3) == VX_OK);
    // An orphaned stream stays so for ever, and so does the refusal.
    uint64_t lease = lease_of_requester(101);
    uint64_t orphan = stream(lease, 101);
    CHECK(attach(orphan, memory(1, 0, 0), 1, 3) == VX_OK);
    CHECK(CALL(lease_end, lease, 1) == VX_OK);
    settle();
    CHECK(iommu_warm_begin() == VX_BUSY);
}

// One run, aligned as asked, for the stream that is named (kernel §3.5).
static void test_contiguous(void)
{
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    uint64_t u = stream(top, 100), d = stream(top, 1);
    CHECK(CALL(mem_create, u, 16, 5, VX_MEM_CONTIGUOUS, 0) == VX_OK);
    uint64_t m = RESULT;
    CHECK(attach(u, m, 5, 3) == VX_OK && RESULT == 1);
    CHECK(segment(0).length == 5 * PAGE_SIZE && !(segment(0).address % 0x10000));
    CHECK(CALL(stream_detach, u, segment(0).address, 5) == VX_OK);
    CHECK(CALL(mem_create, d, 0, 5, VX_MEM_CONTIGUOUS | VX_MEM_UNCACHED, 0) == VX_OK);
    // No stream, too much alignment, past the largest run, or not to be resized.
    CHECK(CALL(mem_create, 0, 0, 1, VX_MEM_CONTIGUOUS, 0) == VX_INVALID);
    CHECK(CALL(mem_create, u, 40, 1, VX_MEM_CONTIGUOUS, 0) == VX_INVALID);
    CHECK(CALL(mem_create, u, 0, 4096, VX_MEM_CONTIGUOUS, 0) == VX_NO_MEMORY);
    CHECK(CALL(mem_create, u, 0, 1, VX_MEM_CONTIGUOUS | VX_MEM_RESIZABLE, 4) == VX_INVALID);
}

static void test_unconfined(void)
{
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    uint64_t u = stream(top, 100), m = memory(130, 0, 0);
    CHECK(attach(u, m, 130, 3) == VX_OK);
    uint64_t n = RESULT, total = 0;
    CHECK(n >= 1 && n <= 130);
    for (uint64_t i = 0; i < n; i++)
        total += segment(i).length;
    CHECK(total == 130 * PAGE_SIZE);
    struct memory *memory_of_m = object_of(m);
    // Each segment is where the pages are, in order.
    uint64_t page = 0;
    for (uint64_t i = 0; i < n; i++) {
        struct vx_segment g = segment(i);
        for (uint64_t at = 0; at < g.length; at += PAGE_SIZE, page++) {
            LOCKED(&memory_of_m->lock);
            uint64_t pa;
            CHECK(memory_page(memory_of_m, page, false, &pa) == VX_OK && pa == g.address + at);
        }
    }
    CHECK(CALL(stream_detach, u, segment(0).address, 130) == VX_OK);
    CHECK(pins_of(m, 0) == 0);
    CHECK(attach(u, m, 4, 3) == VX_OK);
    CHECK(CALL(destroy, u) == VX_OK); // its holder's word for the device
    CHECK(pins_of(m, 0) == 0);
    stream(top, 100);
}

static void test_faults(void)
{
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    uint64_t s = stream(top, 1);
    CHECK(CALL(signal_create, 0) == VX_OK);
    uint64_t signal = RESULT;
    CHECK(CALL(stream_notify, s, signal, 4) == VX_OK);
    iommu_fault(unit, 1, 0x5000, 1, 1, host_now);
    iommu_fault(unit, 1, 0x5000, 1, 1, host_now);
    iommu_fault(unit, 9, 0x5000, 1, 1, host_now); // nobody's
    settle();
    CHECK(CALL(signal_wait, signal, 4, 1, 0) == VX_OK);
    CHECK(CALL(stream_faults, s, OUT(4), 16) == VX_OK && RESULT == 1);
    struct vx_stream_fault f;
    CHECK(space_copy_in(&first->space, &f, OUT(4), sizeof f) == VX_OK);
    CHECK(f.address == 0x5000 && f.direction == 1 && f.kind == 1 && f.count == 2);
    CHECK(mock_sid[1]);
    for (int i = 0; i < 300; i++)
        iommu_fault(unit, 1, 0x6000, 2, 2, host_now);
    settle();
    CHECK(!mock_sid[1]); // quenched
}

static struct stream *stream_object(uint64_t handle)
{
    struct pinned p = {};
    CHECK(handle_get(&first->handles, handle, 1u << VX_KIND_STREAM, &p) == VX_OK);
    struct stream *s = (struct stream *)p.object;
    CHECK(object_hold(p.object));
    handle_release(&p);
    return s;
}

// The destructor never waits at the head of the queue its wake-up is behind.
static void test_end_queue(void)
{
    // A quench kick arrives while the destructor waits for its sync.
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    uint64_t s = stream(top, 1), m = memory(4, 0, 0);
    CHECK(attach(s, m, 4, 3) == VX_OK);
    mock_hold = true;
    struct thread *t = sched_current();
    uint64_t in[7] = {VX_OP_destroy, s};
    memcpy(t->regs.r, in, sizeof in);
    t->regs.r[7] = 999;
    for (int i = 0; i < 5; i++)
        syscall();
    CHECK(t->regs.r[7] == 999);
    for (int i = 0; i < 300; i++)
        iommu_fault(unit, 1, 0x6000, 2, 2, host_now);
    mock_hold = false;
    mock_complete();
    CHECK(again() == VX_OK);
    CHECK(pins_of(m, 0) == 0);

    // An attach in flight lets go after the destructor was queued.
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    s = stream(top, 1), m = memory(100, 0, 0);
    struct stream *held = stream_object(s);
    t = sched_current();
    uint64_t attaching[7] = {VX_OP_stream_attach, s, m, 0, 100, 3, SEGMENTS};
    memcpy(t->regs.r, attaching, sizeof attaching);
    t->regs.r[7] = 999;
    syscall(); // one step of two
    CHECK(t->regs.r[7] == 999 && pins_of(m, 0) == 1);
    stream_destroy(held); // as another thread's destroy does
    (void)object_work(8, 0);
    t->regs.r[0] = VX_OP_stream_attach;
    syscall(); // the handle is revoked: the op is released
    settle();
    CHECK(stream_gone(held) && pins_of(m, 0) == 0 && !mock_sid[1]);
    object_drop((struct object *)held);
}

// A create that met a full queue leaves nothing behind to cut off its retry.
static void test_create_full(void)
{
    start();
    CHECK(exclude(0x10, 0x10, 0) == VX_OK);
    struct vx_dma_identity id = {.type = 1, .requester = 1};
    CHECK(space_copy_out(&first->space, ADDRESS, &id, sizeof id) == VX_OK);
    struct thread *t = sched_current();
    uint64_t in[7] = {VX_OP_stream_create, top, ADDRESS};
    memcpy(t->regs.r, in, sizeof in);
    t->regs.r[7] = 999;
    mock_full = true;
    syscall();
    CHECK(t->regs.r[7] == 999);
    (void)object_work(8, 0);
    mock_full = false;
    CHECK(again() == VX_OK && mock_sid[1]);
    settle();
    CHECK(mock_sid[1]);

    // A name has one spelling.
    struct vx_dma_identity junk = {.type = 2, .name = "d0"};
    junk.name[10] = 1;
    CHECK(space_copy_out(&first->space, ADDRESS, &junk, sizeof junk) == VX_OK);
    CHECK(CALL(stream_create, top, ADDRESS) == VX_NO_RIGHTS);
}

int main(void)
{
    test_end_queue();
    test_create_full();
    test_identities();
    test_attach();
    test_sync();
    test_wedged();
    test_memory();
    test_end();
    test_contiguous();
    test_unconfined();
    test_warm();
    test_faults();
    return TEST_RESULT();
}
