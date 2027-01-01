// SPDX-License-Identifier: BSD-2-Clause
// The SMMUv3 backend under the stream system calls, against a model of the unit
// that walks the real tables, keeps what it has read until told to drop it, and
// takes commands from the real queue (M04-2 §6).
#include <kbase/debug.h>
#include <kbase/frame.h>
#include <kbase/ipc.h>
#include <kbase/lease.h>
#include <kbase/random.h>
#include <kbase/signal.h>
#include <kbase/smmu3.h>
#include <kbase/syscall.h>
#include <kbase/waitset.h>
#include <rt/test.h>

#include "../core/arm64/platform.h"
#include "host/kbase/machine.inc"

#define MIB (UINT64_C(1) << 20)
#define MS UINT64_C(1000000)
#define LOW 5
#define HIGH 6
#define BUFFERS 16
#define ALL_DOMAIN                                                                                 \
    (VX_R_GRANT | VX_R_INSPECT | VX_R_MANAGE | VX_R_DOMAIN_KILL | VX_R_DOMAIN_MAP |                \
     VX_R_DOMAIN_SPAWN)

// ---- the model unit ----

#define TLB 1024
#define CONFIGS 1024

static struct {
    uint32_t idr0, idr1, idr5;
    uint32_t regs[SMMU3_REGS_BYTES / 4];
    uint64_t ste[CONFIGS]; // entries the unit kept: word 0, valid bit set if kept
    uint64_t l1[CONFIGS];  // and the first-level descriptors it read
    bool l1_kept[CONFIGS];
    struct {
        bool used;
        uint16_t asid;
        uint64_t va, pte;
    } tlb[TLB];
    bool hold, fail_next; // no command is taken; the next one is refused
    bool die_at_tlbi;     // from a TLBI of everything on, nothing is taken
    bool mute;            // CR0 is not acknowledged
    bool stick;           // mute once something in CR0 has been
    bool gbpa_stuck;      // an update of GBPA never completes
    bool let_by;          // it was disabled while GBPA did not abort
} model;

// The reserved masters, which read their ranges after every register write and
// every command; none while empty.
static struct watch {
    uint32_t sid;
    uint64_t base;
} watch[4];
static unsigned watches;
static uint32_t watch_faults; // reads that did not get there

// While set, the unit may read its tables in these and nowhere else.
static const struct boot_kept *fence;

static uint64_t host_clock_step; // while the unit is silent, time passes

static void model_reset(void)
{
    memset(&model, 0, sizeof model);
    // Stage 1, AArch64 tables, coherent, two-level stream tables, 16-bit ids.
    model.idr0 = 1u << 1 | 1u << 3 | 1u << 4 | 1u << 27;
    model.idr1 = 16 | 8u << 16 | 8u << 21;
    model.idr5 = 5 | 1u << 4;
}

#define REG(at) model.regs[(at) / 4]
#define REG64(at) ((uint64_t)REG((at) + 4) << 32 | REG(at))

static uint64_t *at_pa(uint64_t pa)
{
    return machine_phys(pa);
}

// A table, descriptor or entry the unit reads for itself.
static uint64_t *at_table(uint64_t pa)
{
    if (fence) {
        bool kept = false;
        for (unsigned k = 0; k < KEPT_PARTS; k++)
            kept = kept || (pa >= fence->span[k].address &&
                            pa < fence->span[k].address + fence->span[k].size);
        CHECK(kept);
    }
    return machine_phys(pa);
}

static void masters(void);

static void model_command(uint64_t first_word, uint64_t second)
{
    uint32_t op = first_word & 0xff, sid = (uint32_t)(first_word >> 32);
    uint16_t asid = (uint16_t)(first_word >> 48);
    switch (op) {
    case 0x03: // CFGI_STE
        model.ste[sid % CONFIGS] = 0;
        break;
    case 0x04: // CFGI_ALL
        memset(model.ste, 0, sizeof model.ste);
        memset(model.l1_kept, 0, sizeof model.l1_kept);
        break;
    case 0x06: // CFGI_CD_ALL
    case 0x46: // SYNC
        break;
    case 0x11: // TLBI_NH_ASID
    case 0x12: // TLBI_NH_VA
    case 0x30: // TLBI_NSNH_ALL
        for (unsigned i = 0; i < TLB; i++) {
            if (op == 0x30 || (model.tlb[i].asid == asid &&
                               (op == 0x11 || model.tlb[i].va == (second & ~UINT64_C(0xfff)))))
                model.tlb[i].used = false;
        }
        break;
    default:
        CHECK(!"a command the model does not know");
    }
}

static void model_run(void)
{
    while (!model.hold && REG(0x20) & 1u << 3 && !((REG(0x60) ^ REG(0x64)) & 1) &&
           (REG(0x9c) & 0x1ff) != REG(0x98)) {
        if (model.fail_next) {
            model.fail_next = false;
            REG(0x60) ^= 1;
            break;
        }
        const uint64_t *c =
            at_pa((REG64(0x90) & UINT64_C(0x0000ffffffffffe0)) + (REG(0x9c) & 0xff) * 16);
        if (model.die_at_tlbi && (c[0] & 0xff) == 0x30) {
            model.hold = true;
            break;
        }
        model_command(c[0], c[1]);
        REG(0x9c) = (REG(0x9c) + 1) & 0x1ff;
        masters();
    }
}

static uint32_t model_read(void *, uint32_t at)
{
    switch (at) {
    case 0x0:
        return model.idr0;
    case 0x4:
        return model.idr1;
    case 0x14:
        return model.idr5;
    default:
        model_run();
        if (model.hold || model.mute || model.gbpa_stuck)
            host_now += host_clock_step;
        return REG(at);
    }
}

static void model_write(void *, uint32_t at, uint32_t value)
{
    if (at == 0x44 && !model.gbpa_stuck)
        value &= ~(1u << 31); // the update is done
    if (at == 0x20 && REG(0x20) & 1 && !(value & 1) && !(REG(0x44) & 1u << 20))
        model.let_by = true;
    REG(at) = value;
    if (at == 0x20 && !model.mute)
        REG(0x24) = value;
    if (at == 0x20 && value && model.stick)
        model.mute = true;
    if (at == 0x50)
        REG(0x54) = value;
    model_run();
    masters();
}

static void model_write64(void *, uint32_t at, uint64_t value)
{
    REG(at) = (uint32_t)value;
    REG(at + 4) = (uint32_t)(value >> 32);
}

static const struct smmu3_io io = {model_read, model_write, model_write64};

static void event(uint32_t type, uint32_t sid, uint64_t address, bool write)
{
    if (type == 0x02 && !(REG(0x2c) & 1u << 1))
        return; // bad stream ids are not recorded
    uint32_t prod = REG(0x100a8), slot = prod & 0x7f;
    uint64_t *e = at_pa((REG64(0xa0) & UINT64_C(0x0000ffffffffffe0)) + slot * 32);
    e[0] = type | (uint64_t)sid << 32;
    e[1] = (uint64_t)!write << 35;
    e[2] = address;
    REG(0x100a8) = (prod + 1) & 0xff;
}

// One access by the device with this stream id: true and *pa if it gets there.
static bool translate(uint32_t sid, uint64_t va, bool write, uint64_t *pa)
{
    if (!(REG(0x20) & 1)) { // off: aborting, or letting everything by
        if (REG(0x44) & 1u << 20)
            return false;
        *pa = va;
        return true;
    }
    uint32_t cfg = REG(0x88), bits = cfg & 63;
    uint64_t base = REG64(0x80) & UINT64_C(0x0000ffffffffffc0);
    if (sid >> bits) {
        event(0x02, sid, va, write);
        return false;
    }
    uint64_t ste = model.ste[sid];
    if (!ste) {
        uint64_t entry = base + (uint64_t)sid * 64;
        if (cfg >> 16 & 3) {
            if (!model.l1_kept[sid >> 8]) {
                model.l1[sid >> 8] = at_table(base)[sid >> 8];
                model.l1_kept[sid >> 8] = true;
            }
            uint64_t first_level = model.l1[sid >> 8];
            if (!(first_level & 31)) {
                event(0x02, sid, va, write);
                return false;
            }
            entry = (first_level & UINT64_C(0x0000ffffffffffc0)) + (sid & 0xff) * 64;
        }
        ste = at_table(entry)[0];
        CHECK(ste & 1);
        model.ste[sid] = ste;
    }
    if ((ste >> 1 & 7) == 0)
        return false;          // abort, and nothing recorded
    if ((ste >> 1 & 7) == 4) { // bypass, as firmware leaves them
        *pa = va;
        return true;
    }
    CHECK((ste >> 1 & 7) == 5);
    const uint64_t *cd = at_table(ste & UINT64_C(0x000fffffffffffc0));
    CHECK(cd[0] >> 31 & 1 && cd[0] >> 41 & 1 && (cd[0] & 63) == 25);
    uint16_t asid = (uint16_t)(cd[0] >> 48);
    uint64_t page = va & ~UINT64_C(0xfff), pte = 0;
    unsigned free_slot = TLB;
    for (unsigned i = 0; i < TLB; i++) {
        if (!model.tlb[i].used)
            free_slot = i;
        else if (model.tlb[i].asid == asid && model.tlb[i].va == page)
            pte = model.tlb[i].pte;
    }
    if (!pte) {
        uint64_t table = cd[1] & UINT64_C(0x0000fffffffff000);
        for (unsigned level = 1; level <= 3; level++) {
            uint64_t d = va >> 39 ? 0 : at_table(table)[va >> (39 - 9 * level) & 511];
            if (!(d & 1)) {
                event(0x10, sid, va, write);
                return false;
            }
            table = d & UINT64_C(0x0000fffffffff000);
            pte = d;
        }
        CHECK(free_slot < TLB);
        model.tlb[free_slot].used = true;
        model.tlb[free_slot].asid = asid;
        model.tlb[free_slot].va = page;
        model.tlb[free_slot].pte = pte;
    }
    if (write && pte & 1u << 7) {
        event(0x13, sid, va, write);
        return false;
    }
    *pa = (pte & UINT64_C(0x0000fffffffff000)) | (va & 0xfff);
    return true;
}

// With nothing kept by the unit, as if it had just evicted it all: a torn or
// missing entry shows.
static void masters(void)
{
    static typeof(model.tlb) kept_tlb;
    for (unsigned i = 0; i < watches; i++) {
        uint32_t sid = watch[i].sid;
        uint64_t ste = model.ste[sid], pa = 0;
        bool l1 = model.l1_kept[sid >> 8];
        memcpy(kept_tlb, model.tlb, sizeof kept_tlb);
        model.ste[sid] = 0;
        model.l1_kept[sid >> 8] = false;
        memset(model.tlb, 0, sizeof model.tlb);
        if (!translate(sid, watch[i].base, true, &pa) || pa != watch[i].base)
            watch_faults++;
        model.ste[sid] = ste;
        model.l1_kept[sid >> 8] = l1;
        memcpy(model.tlb, kept_tlb, sizeof kept_tlb);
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
    smmu3_reset();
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

#define RW (VX_MAP_READ | VX_MAP_WRITE)
#define ADDRESS OUT(2) // the identity
#define SEGMENTS OUT(3)
#define FAULTS OUT(4)

static uint64_t top;
static struct smmu3 *smmu;

static uint32_t start_unit(uint32_t max_sid, struct smmu3 **out)
{
    const struct smmu3_config c = {.max_sid = max_sid, .top = 1};
    return smmu3_start(&io, nullptr, &c, out);
}

static void start(void)
{
    model_reset();
    boot(1);
    CHECK(start_unit(0x3ff, &smmu) == VX_OK);
    CHECK(iommu_route_pci(0, 0x400, smmu3_unit(smmu), 0) == VX_OK);
    CHECK(CALL(lease_root, 0) == VX_OK);
    top = RESULT;
    CHECK(space_copy_out(&first->space, OUT(1), &(struct vx_range){}, sizeof(struct vx_range)) ==
          VX_OK);
    CHECK(CALL(stream_exclude, top, 0, OUT(1), 0) == VX_OK);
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

static uint64_t frame_at(uint64_t m, uint64_t n)
{
    struct memory *memory = object_of(m);
    LOCKED(&memory->lock);
    uint64_t pa;
    CHECK(memory_page(memory, n, false, &pa) == VX_OK && pa);
    return pa;
}

static unsigned pins_of(uint64_t m, uint64_t n)
{
    struct memory *memory = object_of(m);
    LOCKED(&memory->lock);
    uint64_t pa;
    CHECK(memory_page(memory, n, false, &pa) == VX_OK && pa);
    return atomic_load(&frame_of(pa)->pins);
}

// Events read, and how many of them the stream has: the last one in *f.
static uint32_t faults(uint64_t s, struct vx_stream_fault *f)
{
    (void)smmu3_interrupt(smmu);
    CHECK(CALL(stream_faults, s, FAULTS, 16) == VX_OK);
    uint32_t n = (uint32_t)RESULT;
    if (n)
        CHECK(space_copy_in(&first->space, f, FAULTS + (n - 1) * sizeof *f, sizeof *f) == VX_OK);
    return n;
}

static void test_translation(void)
{
    start();
    uint64_t s = stream(top, 0x123), m = memory(40, 0, 0), pa;
    struct vx_stream_fault f;
    CHECK(!translate(0x123, 0x100000, false, &pa)); // nothing is mapped
    CHECK(faults(s, &f) == 1 && f.kind == 1 && f.direction == 1 && f.address == 0x100000);

    CHECK(attach(s, m, 40, 3) == VX_OK);
    struct vx_segment g = segment(0);
    for (unsigned i = 0; i < 40; i++) {
        CHECK(translate(0x123, g.address + i * PAGE_SIZE + 8, true, &pa));
        CHECK(pa == frame_at(m, i) + 8 && pins_of(m, i) == 1);
    }
    CHECK(!translate(0x123, g.address + g.length, false, &pa)); // the guard
    CHECK(faults(s, &f) == 1 && f.kind == 1);

    CHECK(attach(s, m, 2, 1) == VX_OK);
    struct vx_segment r = segment(0);
    CHECK(translate(0x123, r.address, false, &pa) && pa == frame_at(m, 0));
    CHECK(!translate(0x123, r.address, true, &pa));
    CHECK(faults(s, &f) == 1 && f.kind == 2 && f.direction == 2);

    // Detached: what the unit had kept is gone with it.
    CHECK(CALL(stream_detach, s, g.address, 40) == VX_OK);
    for (unsigned i = 0; i < 40; i++)
        CHECK(!translate(0x123, g.address + i * PAGE_SIZE, false, &pa));
    CHECK(pins_of(m, 39) == 0);
    CHECK(translate(0x123, r.address, false, &pa));
    // Another stream id is nobody's: its entry aborts.
    CHECK(!translate(0x124, r.address, false, &pa));

    CHECK(CALL(destroy, s) == VX_OK);
    settle();
    CHECK(!translate(0x123, r.address, false, &pa));
    CHECK(pins_of(m, 0) == 0);
}

static void test_held(void)
{
    start();
    uint64_t s = stream(top, 1), m = memory(4, 0, 0), pa;
    CHECK(attach(s, m, 4, 3) == VX_OK);
    struct vx_segment g = segment(0);
    CHECK(translate(1, g.address, true, &pa));
    model.hold = true; // the unit takes no command
    struct thread *t = sched_current();
    uint64_t in[7] = {VX_OP_stream_detach, s, g.address, 4};
    memcpy(t->regs.r, in, sizeof in);
    t->regs.r[7] = 999;
    for (int i = 0; i < 20; i++)
        syscall();
    CHECK(t->regs.r[7] == 999 && pins_of(m, 0) == 1); // still reachable
    model.hold = false;
    CHECK(again() == VX_OK);
    CHECK(!translate(1, g.address, false, &pa) && pins_of(m, 0) == 0);
}

static void test_command_error(void)
{
    start();
    uint64_t s = stream(top, 1), m = memory(4, 0, 0), pa;
    CHECK(attach(s, m, 4, 3) == VX_OK);
    struct vx_segment g = segment(0);
    CHECK(translate(1, g.address, true, &pa));
    model.fail_next = true; // the first invalidation is refused
    CHECK(CALL(stream_detach, s, g.address, 4) == VX_OK);
    CHECK(!((REG(0x60) ^ REG(0x64)) & 1)); // acknowledged
    CHECK(!translate(1, g.address, false, &pa) && pins_of(m, 0) == 0);
}

// The interrupt is an edge: what one call leaves it says, and a call that
// leaves nothing has seen the queue empty.
static void test_backlog(void);

// Messages: every translation has the doorbell at its own address, and no
// attach is given it.
static void test_doorbell(void)
{
    start();
    uint64_t doorbell = 2 * MIB, pa;
    iommu_set_doorbell(doorbell);
    uint64_t s = stream(top, 1), m = memory(4, 0, 0);
    CHECK(translate(1, doorbell + 0x40, true, &pa) && pa == doorbell + 0x40);
    CHECK(CALL(stream_reach, s, doorbell, 64 * PAGE_SIZE) == VX_OK);
    CHECK(attach(s, m, 4, 3) == VX_OK && segment(0).address >= doorbell + PAGE_SIZE);
    CHECK(CALL(destroy, s) == VX_OK);
    settle();
    CHECK(!translate(1, doorbell, true, &pa));
}

static void test_backlog(void)
{
    start();
    uint64_t s = stream(top, 1), pa;
    struct vx_stream_fault f;
    for (unsigned i = 0; i < 100; i++)
        CHECK(!translate(1, 0x200000 + i * PAGE_SIZE, false, &pa));
    CHECK(smmu3_interrupt(smmu));
    CHECK(!smmu3_interrupt(smmu));
    CHECK(faults(s, &f) == 16 && f.address == 0x200000 + 99 * PAGE_SIZE);
    // With the interrupt not yet taken, what asks for the faults has them.
    CHECK(!translate(1, 0x300000, false, &pa));
    CHECK(CALL(stream_faults, s, FAULTS, 16) == VX_OK && RESULT == 1);
    CHECK(!(model.regs[0x20 / 4] & 1u << 4)); // no ATS, nothing to check
    model_reset();
    model.idr0 |= 1u << 10;
    struct smmu3 *other;
    CHECK(start_unit(0xff, &other) == VX_OK);
    CHECK(model.regs[0x20 / 4] & 1u << 4);
}

static void test_bring_up(void)
{
    start();
    struct smmu3 *other;
    model_reset();
    model.idr0 &= ~(1u << 1); // no stage 1: left aborting
    CHECK(start_unit(0xff, &other) == VX_UNSUPPORTED);
    CHECK(model.regs[0x44 / 4] & 1u << 20);
    model_reset();
    model.idr0 &= ~(3u << 27); // a linear table
    CHECK(start_unit(0xff, &other) == VX_OK);
    CHECK(model.regs[0x88 / 4] >> 16 == 0 && (model.regs[0x88 / 4] & 63) == 8);
    uint64_t pa;
    CHECK(!translate(5, 0x100000, false, &pa));
}

// Before a warm boot: aborting, off, and no interrupt.
static void test_stop(void)
{
    start();
    struct smmu3 *other;
    model_reset();
    CHECK(start_unit(0xff, &other) == VX_OK);
    CHECK(model.regs[0x20 / 4] & 1);
    CHECK(smmu3_stop(other));
    CHECK(model.regs[0x20 / 4] == 0 && model.regs[0x50 / 4] == 0);
    CHECK(model.regs[0x44 / 4] & 1u << 20);
}

// ---- reserved streams, kept memory and adoption (M04-2 §4.1, §4.8) ----

#define UNIT UINT64_C(0x9050000)
#define LOW_SID 0x10
#define HIGH_SID 0x11
#define LOW_RANGE (1 * MIB) // in the reach, where an attach would go first
#define HIGH_RANGE UINT64_C(0x90000000)

static const struct smmu3_reserved ranges[] = {
    {.base = LOW_RANGE, .length = MIB, .sid = LOW_SID},
    {.base = HIGH_RANGE, .length = 2 * MIB, .sid = HIGH_SID, .flags = IOMMU_DEVICE},
};

static uint32_t start_kept(const struct boot_kept *kept, struct smmu3 **out)
{
    const struct smmu3_config c = {.base = UNIT,
                                   .max_sid = 0x3ff,
                                   .top = 1,
                                   .reserved = ranges,
                                   .reserved_count = 2,
                                   .kept = kept};
    return smmu3_start(&io, nullptr, &c, out);
}

static void watch_both(void)
{
    watch[0] = (struct watch){LOW_SID, LOW_RANGE};
    watch[1] = (struct watch){HIGH_SID, HIGH_RANGE};
    watches = 2;
    watch_faults = 0;
}

// A unit firmware left letting everything by, brought up with the two ranges,
// its masters reading throughout.
static void start_reserved(struct boot_kept *kept)
{
    model_reset();
    host_clock_step = 10 * MS;
    fence = nullptr;
    boot(1);
    watch_both();
    CHECK(start_kept(nullptr, &smmu) == VX_OK);
    CHECK(watch_faults == 0 && !smmu3_adopted(smmu));
    CHECK(smmu3_kept(smmu, kept) && kept->unit == UNIT);
    CHECK(iommu_route_pci(0, 0x400, smmu3_unit(smmu), 0) == VX_OK);
    CHECK(CALL(lease_root, 0) == VX_OK);
    top = RESULT;
    CHECK(space_copy_out(&first->space, OUT(1), &(struct vx_range){}, sizeof(struct vx_range)) ==
          VX_OK);
    CHECK(CALL(stream_exclude, top, 0, OUT(1), 0) == VX_OK);
}

// The next kernel: the Stream core and the backend start over, the memory and
// the unit are as they were left.
static uint32_t next_kernel(const struct boot_kept *kept, struct smmu3 **out)
{
    iommu_reset();
    smmu3_reset();
    return start_kept(kept, out);
}

static bool reaches(uint32_t sid, uint64_t va)
{
    uint64_t pa = 0;
    return translate(sid, va, true, &pa) && pa == va;
}

// Nothing but the reserved ids' own ranges is reached, and no queue or
// interrupt is on.
static void check_parked(const struct boot_kept *kept, uint64_t attached)
{
    uint64_t pa;
    CHECK(REG(0x20) == 1u && REG(0x50) == 0);
    memset(model.ste, 0, sizeof model.ste);
    memset(model.tlb, 0, sizeof model.tlb);
    memset(model.l1_kept, 0, sizeof model.l1_kept);
    fence = kept;
    CHECK(reaches(LOW_SID, LOW_RANGE) && reaches(HIGH_SID, HIGH_RANGE + MIB));
    CHECK(!translate(LOW_SID, attached, false, &pa));
    CHECK(!reaches(LOW_SID, HIGH_RANGE) && !reaches(HIGH_SID, LOW_RANGE));
    for (uint32_t sid = 0; sid < 0x400; sid++)
        if (sid != LOW_SID && sid != HIGH_SID)
            CHECK(!translate(sid, attached, false, &pa));
    fence = nullptr;
}

static void test_reserved(void)
{
    struct boot_kept kept;
    start_reserved(&kept);
    uint64_t pa;
    CHECK(reaches(LOW_SID, LOW_RANGE) && !reaches(LOW_SID, HIGH_RANGE));
    CHECK(!translate(0x12, LOW_RANGE, false, &pa));
    // A claimed stream keeps its ranges, and no attachment is put in one.
    uint64_t s = stream(top, LOW_SID), m = memory(4, 0, 0);
    CHECK(attach(s, m, 4, 3) == VX_OK);
    struct vx_segment g = segment(0);
    CHECK(g.address >= LOW_RANGE + MIB);
    CHECK(translate(LOW_SID, g.address, true, &pa) && pa == frame_at(m, 0));
    CHECK(reaches(LOW_SID, LOW_RANGE));
    // Released to its ranges, not to abort; and again.
    CHECK(CALL(destroy, s) == VX_OK);
    settle();
    CHECK(reaches(LOW_SID, LOW_RANGE) && !translate(LOW_SID, g.address, false, &pa));
    CHECK(pins_of(m, 0) == 0);
    s = stream(top, LOW_SID);
    CHECK(attach(s, m, 4, 3) == VX_OK);
    g = segment(0);
    // Quenched to its ranges.
    for (unsigned i = 0; i < 256; i++) {
        CHECK(!translate(LOW_SID, HIGH_RANGE, false, &pa));
        (void)smmu3_interrupt(smmu);
    }
    settle();
    CHECK(reaches(LOW_SID, LOW_RANGE) && !translate(LOW_SID, g.address, false, &pa));
    CHECK(watch_faults == 0);
}

static void test_adopt(void)
{
    struct boot_kept kept, again;
    start_reserved(&kept);
    uint64_t s = stream(top, LOW_SID), other = stream(top, 0x20), m = memory(4, 0, 0), pa;
    CHECK(attach(s, m, 4, 3) == VX_OK);
    struct vx_segment g = segment(0);
    CHECK(attach(other, m, 4, 3) == VX_OK);
    CHECK(translate(LOW_SID, g.address, true, &pa));
    CHECK(smmu3_stop(smmu));
    CHECK(watch_faults == 0);
    check_parked(&kept, g.address);
    // Two warm boots over: the banks take turns.
    for (unsigned boots = 0; boots < 2; boots++) {
        watches = 2;
        CHECK(next_kernel(&kept, &smmu) == VX_OK);
        CHECK(smmu3_adopted(smmu) && watch_faults == 0);
        CHECK(smmu3_kept(smmu, &again) && !memcmp(&again, &kept, sizeof kept));
        CHECK(REG(0x20) == (1u | 1u << 2 | 1u << 3));
        CHECK(reaches(LOW_SID, LOW_RANGE) && reaches(HIGH_SID, HIGH_RANGE));
        CHECK(!translate(LOW_SID, g.address, false, &pa));
        CHECK(!translate(0x20, g.address, false, &pa));
        const uint64_t *e =
            at_pa(at_pa(kept.span[KEPT_TABLE].address)[0] & UINT64_C(0x0000ffffffffffc0)) +
            LOW_SID * 8;
        CHECK(at_pa(e[0] & UINT64_C(0x000fffffffffffc0))[0] >> 48 == (boots ? 1 : 33));
        CHECK(smmu3_stop(smmu));
        check_parked(&kept, g.address);
    }
}

// The kernel adopting dies once it has started on the entries: the next finds
// no record to trust, and the unit stays as it is, translating.
static void test_adopt_dies(void)
{
    struct boot_kept kept;
    start_reserved(&kept);
    CHECK(smmu3_stop(smmu));
    model.die_at_tlbi = true;
    CHECK(next_kernel(&kept, &smmu) == VX_TIMED_OUT);
    model.die_at_tlbi = model.hold = false;
    CHECK(watch_faults == 0 && REG(0x20) == 1u); // on, and reading no queue
    CHECK(next_kernel(&kept, &smmu) == VX_UNSUPPORTED);
    CHECK(REG(0x20) == 1u && watch_faults == 0);
    CHECK(reaches(LOW_SID, LOW_RANGE) && reaches(HIGH_SID, HIGH_RANGE));
}

// Each thing the dead kernel could have left wrong in what it kept.
static void test_adopt_refused(void)
{
    for (unsigned broken = 0; broken < 7; broken++) {
        struct boot_kept kept, named;
        start_reserved(&kept);
        CHECK(smmu3_stop(smmu));
        named = kept;
        uint64_t *header = at_pa(kept.span[KEPT_HEADER].address);
        uint64_t *first_level = at_pa(kept.span[KEPT_TABLE].address);
        switch (broken) {
        case 0:                             // a header its CRC does not cover
            header[3] ^= UINT64_C(1) << 32; // the bank
            break;
        case 1: // a first-level descriptor that points elsewhere
            first_level[1] = first_level[0];
            break;
        case 2: // another unit's record
            named.unit += 0x10000;
            break;
        case 3: // spans the header does not have
            named.span[KEPT_BANKS].address += named.span[KEPT_BANKS].size;
            break;
        case 4: // the unit's table is not the one recorded
            REG(0x80) += 0x10000;
            break;
        case 5: // no header at all
            header[0] = 0;
            break;
        default:
            break;
        }
        watches = broken == 4 ? 0 : 2;
        uint32_t regs[4] = {REG(0x20), REG(0x44), REG(0x80), REG(0x90)};
        CHECK(next_kernel(broken == 6 ? nullptr : &named, &smmu) == VX_UNSUPPORTED);
        // Left as found.
        CHECK(regs[0] == REG(0x20) && regs[1] == REG(0x44) && regs[2] == REG(0x80) &&
              regs[3] == REG(0x90));
        CHECK(watch_faults == 0);
    }
}

// A good header over entries that are not: each is written again, and only the
// corrupt reserved one aborts on the way.
static void test_adopt_corrupt_entry(void)
{
    struct boot_kept kept;
    start_reserved(&kept);
    CHECK(smmu3_stop(smmu));
    uint64_t *l2 = at_pa(kept.span[KEPT_TABLES].address);
    l2[LOW_SID * 8 + 3] = 0xbad;
    l2[0x20 * 8 + 0] = l2[LOW_SID * 8 + 0]; // an id nobody has, given a domain
    watch[0] = watch[1];
    watches = 1; // the sound one never aborts
    CHECK(next_kernel(&kept, &smmu) == VX_OK && watch_faults == 0);
    uint64_t pa;
    CHECK(l2[LOW_SID * 8 + 3] == 0 && reaches(LOW_SID, LOW_RANGE));
    CHECK(!translate(0x20, LOW_RANGE, false, &pa));
}

// A unit that does not take the stop's commands is cut off, with nothing left to
// adopt; one that does not answer at all needs a reset.
static void test_stop_silent(void)
{
    struct boot_kept kept;
    start_reserved(&kept);
    watches = 0;
    model.hold = true;
    CHECK(smmu3_stop(smmu));
    model.hold = false;
    CHECK(REG(0x20) == 0 && REG(0x44) & 1u << 20);
    CHECK(at_pa(kept.span[KEPT_HEADER].address)[0] == 0);
    // Off, so the next kernel brings it up, in the memory already kept.
    struct boot_kept again;
    CHECK(next_kernel(&kept, &smmu) == VX_OK && !smmu3_adopted(smmu));
    CHECK(smmu3_kept(smmu, &again) && !memcmp(&again, &kept, sizeof kept));
    model.mute = true;
    CHECK(!smmu3_stop(smmu));
}

// A unit that answers neither its start nor the stop after it is one a warm
// boot cannot leave behind; and no message address stays for it to write to.
static void test_strayed(void)
{
    model_reset();
    host_clock_step = 10 * MS;
    boot(1);
    CHECK(!smmu3_strayed());
    model.idr0 |= 1u << 13;
    REG(0x68) = REG(0xb0) = 0x1000;
    CHECK(start_unit(0xff, &smmu) == VX_OK);
    CHECK(!REG(0x68) && !REG(0xb0));
    model_reset();
    model.stick = true;
    CHECK(start_unit(0xff, &smmu) == VX_TIMED_OUT);
    CHECK(smmu3_strayed());
}

// ---- a unit firmware left enabled (M04-2 §4.1) ----

// Its stream table, every id bypassing, and its queues: memory the kernel will
// think free, so nothing of it may be written.
#define FIRMWARE_SID_BITS 10
static struct firmware {
    uint64_t table, cmdq, eventq;
    uint8_t copy[(64u << FIRMWARE_SID_BITS) + 2 * PAGE_SIZE];
} firmware;

static void firmware_leaves_on(void)
{
    model_reset();
    host_clock_step = 10 * MS;
    boot(1);
    firmware.table = frame_alloc(4);
    firmware.cmdq = frame_alloc(0);
    firmware.eventq = frame_alloc(0);
    uint64_t *e = at_pa(firmware.table);
    for (uint32_t i = 0; i < 1u << FIRMWARE_SID_BITS; i++)
        e[i * 8] = 1 | 4 << 1;
    memset(at_pa(firmware.cmdq), 0xa5, PAGE_SIZE);
    memset(at_pa(firmware.eventq), 0x5a, PAGE_SIZE);
    memcpy(firmware.copy, e, 64u << FIRMWARE_SID_BITS);
    memcpy(firmware.copy + (64u << FIRMWARE_SID_BITS), at_pa(firmware.cmdq), PAGE_SIZE);
    memcpy(firmware.copy + (64u << FIRMWARE_SID_BITS) + PAGE_SIZE, at_pa(firmware.eventq),
           PAGE_SIZE);
    REG(0x80) = (uint32_t)firmware.table;
    REG(0x84) = (uint32_t)(firmware.table >> 32);
    REG(0x88) = FIRMWARE_SID_BITS;
    REG(0x90) = (uint32_t)firmware.cmdq | 8;
    REG(0x94) = (uint32_t)(firmware.cmdq >> 32);
    REG(0xa0) = (uint32_t)firmware.eventq | 7;
    REG(0xa4) = (uint32_t)(firmware.eventq >> 32);
    REG(0x98) = REG(0x9c) = 5;
    REG(0x20) = REG(0x24) = 1u | 1u << 2 | 1u << 3;
    REG(0x50) = REG(0x54) = 1u | 1u << 2;
    REG(0x44) = 0; // and letting everything by once off, if not told otherwise
}

static bool firmware_untouched(void)
{
    size_t n = 64u << FIRMWARE_SID_BITS;
    return !memcmp(at_pa(firmware.table), firmware.copy, n) &&
           !memcmp(at_pa(firmware.cmdq), firmware.copy + n, PAGE_SIZE) &&
           !memcmp(at_pa(firmware.eventq), firmware.copy + n + PAGE_SIZE, PAGE_SIZE);
}

static uint32_t start_found(bool permit, bool ranged, uint32_t range_count, struct smmu3 **out)
{
    const struct smmu3_config c = {.base = UNIT,
                                   .max_sid = 0xff,
                                   .top = 1,
                                   .reserved = ranges,
                                   .reserved_count = range_count,
                                   .ranged = ranged,
                                   .take_over = permit};
    return smmu3_start(&io, nullptr, &c, out);
}

// The row "the platform record allows it and no range": with a command error
// firmware left, too.
static void test_take_over(void)
{
    for (unsigned error = 0; error < 2; error++) {
        firmware_leaves_on();
        uint64_t pa;
        CHECK(translate(5, 0x100000, true, &pa));
        REG(0x60) = error;
        CHECK(start_found(true, false, 0, &smmu) == VX_OK);
        CHECK(smmu3_taken(smmu) && !smmu3_adopted(smmu) && !smmu3_strayed());
        CHECK(!model.let_by && firmware_untouched());
        CHECK(REG(0x44) & 1u << 20 && REG(0x20) == (1u | 1u << 2 | 1u << 3));
        CHECK((REG(0x80) & ~0x3fu) != (uint32_t)firmware.table);
        // No error left active, and no command replaced: the three of a
        // bring-up are all that were queued.
        CHECK(REG(0x60) == REG(0x64) && REG(0x98) == 3 && REG(0x9c) == 3);
        CHECK(!translate(5, 0x100000, true, &pa));
        // And DMA goes through it, as through any other.
        CHECK(iommu_route_pci(0, 0x100, smmu3_unit(smmu), 0) == VX_OK);
        CHECK(CALL(lease_root, 0) == VX_OK);
        top = RESULT;
        CHECK(space_copy_out(&first->space, OUT(1), &(struct vx_range){},
                             sizeof(struct vx_range)) == VX_OK);
        CHECK(CALL(stream_exclude, top, 0, OUT(1), 0) == VX_OK);
        uint64_t s = stream(top, 5), m = memory(1, 0, 0);
        CHECK(attach(s, m, 1, 3) == VX_OK);
        CHECK(translate(5, segment(0).address, true, &pa) && pa == frame_at(m, 0));
        CHECK(firmware_untouched());
    }
}

// "otherwise: refuse". With no range the unit is cut off, since what it reads
// is nobody's; with one it is not touched.
static void test_take_over_refused(void)
{
    uint64_t pa;
    struct smmu3 *u;
    // No platform entry; and a unit this kernel cannot drive, permitted or not.
    for (unsigned why = 0; why < 2; why++) {
        firmware_leaves_on();
        if (why)
            model.idr1 |= 1u << 30; // TABLES_PRESET
        CHECK(start_found(why, false, 0, &u) == VX_UNSUPPORTED);
        CHECK(REG(0x20) == 0 && REG(0x44) & 1u << 20 && !model.let_by && !smmu3_strayed());
        CHECK(REG(0x50) == 0);
        CHECK(!translate(5, 0x100000, true, &pa) && firmware_untouched());
    }
    // A range behind it, mapped or ignored, whatever the platform says.
    for (unsigned count = 0; count < 2; count++) {
        firmware_leaves_on();
        CHECK(start_found(true, true, count, &u) == VX_UNSUPPORTED);
        CHECK(REG(0x20) == (1u | 1u << 2 | 1u << 3) && REG(0x44) == 0);
        CHECK(translate(5, 0x100000, true, &pa) && firmware_untouched() && !smmu3_strayed());
    }
    // One that will not abort is not disabled, which would let everything by.
    firmware_leaves_on();
    model.gbpa_stuck = true;
    CHECK(start_found(true, false, 0, &u) == VX_TIMED_OUT);
    CHECK(REG(0x20) & 1 && !model.let_by && smmu3_strayed() && firmware_untouched());
    // One that does not acknowledge being disabled only a reset will stop.
    firmware_leaves_on();
    model.mute = true;
    CHECK(start_found(true, false, 0, &u) == VX_TIMED_OUT);
    CHECK(!model.let_by && smmu3_strayed() && firmware_untouched());
    host_clock_step = 0;
}

static void test_platform_table(void)
{
    uint8_t header[36] = {};
    memcpy(header + 10, "CIXTEK", 6);
    memcpy(header + 16, "SKY1EDK2", 8);
    CHECK(platform_takes_over(header, sizeof header, 0x0B010000));
    CHECK(!platform_takes_over(header, sizeof header, 0x0B1B0000)); // the display's
    CHECK(!platform_takes_over(header, 35, 0x0B010000));
    header[23] = '3';
    CHECK(!platform_takes_over(header, sizeof header, 0x0B010000));
    header[23] = '2';
    header[10] = 'X';
    CHECK(!platform_takes_over(header, sizeof header, 0x0B010000));
}

// Lines that storm are given up: after a hundred interrupts running that find
// nothing, or more than a thousand in a second whatever they find.
static void test_storm(void)
{
    bool left;
    uint64_t pa;
    start();
    for (unsigned i = 0; i < 99; i++)
        CHECK(!smmu3_line_interrupt(smmu, &left) && !left);
    // An event breaks the run.
    CHECK(!translate(1, 0x200000, false, &pa));
    uint64_t s = stream(top, 1);
    CHECK(!translate(1, 0x200000, false, &pa));
    CHECK(!smmu3_line_interrupt(smmu, &left));
    for (unsigned i = 0; i < 99; i++)
        CHECK(!smmu3_line_interrupt(smmu, &left));
    CHECK(smmu3_line_interrupt(smmu, &left));
    CHECK(!smmu3_line_interrupt(smmu, &left)); // said once
    // The queue is still read, for the poll and for whoever asks.
    struct vx_stream_fault f;
    CHECK(!translate(1, 0x300000, false, &pa));
    CHECK(faults(s, &f) >= 1 && f.address == 0x300000);

    // Events each time, a second's worth after another: no storm.
    start();
    for (unsigned second = 0; second < 3; second++, host_now += 1000 * MS) {
        for (unsigned i = 0; i < 1000; i++) {
            event(0x10, 0x50, 0, false); // nobody's stream
            CHECK(!smmu3_line_interrupt(smmu, &left));
        }
    }
    for (unsigned i = 0; i < 1000; i++) {
        event(0x10, 0x50, 0, false);
        CHECK(!smmu3_line_interrupt(smmu, &left));
    }
    event(0x10, 0x50, 0, false);
    CHECK(smmu3_line_interrupt(smmu, &left));
}

// A range may end where the input addresses do.
static void test_top_range(void)
{
    model_reset();
    boot(1);
    const struct smmu3_reserved last = {
        .base = (UINT64_C(1) << 39) - PAGE_SIZE, .length = PAGE_SIZE, .sid = LOW_SID};
    const struct smmu3_config c = {
        .base = UNIT, .max_sid = 0xff, .top = 1, .reserved = &last, .reserved_count = 1};
    CHECK(smmu3_start(&io, nullptr, &c, &smmu) == VX_OK);
    CHECK(reaches(LOW_SID, last.base));
}

int main(void)
{
    test_strayed();
    test_top_range();
    test_reserved();
    test_adopt();
    test_adopt_dies();
    test_adopt_refused();
    test_adopt_corrupt_entry();
    test_stop_silent();
    watches = 0;
    host_clock_step = 0;
    test_translation();
    test_held();
    test_command_error();
    test_doorbell();
    test_backlog();
    test_bring_up();
    test_stop();
    test_take_over();
    test_take_over_refused();
    test_platform_table();
    test_storm();
    return TEST_RESULT();
}
