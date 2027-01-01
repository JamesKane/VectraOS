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
} model;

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
        model_command(c[0], c[1]);
        REG(0x9c) = (REG(0x9c) + 1) & 0x1ff;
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
        return REG(at);
    }
}

static void model_write(void *, uint32_t at, uint32_t value)
{
    if (at == 0x44)
        value &= ~(1u << 31); // the update is done
    REG(at) = value;
    if (at == 0x20)
        REG(0x24) = value;
    if (at == 0x50)
        REG(0x54) = value;
    model_run();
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
    if (!(REG(0x20) & 1)) {
        CHECK(REG(0x44) & 1u << 20); // off, and aborting
        return false;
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
                model.l1[sid >> 8] = at_pa(base)[sid >> 8];
                model.l1_kept[sid >> 8] = true;
            }
            uint64_t first_level = model.l1[sid >> 8];
            if (!(first_level & 31)) {
                event(0x02, sid, va, write);
                return false;
            }
            entry = (first_level & UINT64_C(0x0000ffffffffffc0)) + (sid & 0xff) * 64;
        }
        ste = at_pa(entry)[0];
        CHECK(ste & 1);
        model.ste[sid] = ste;
    }
    if ((ste >> 1 & 7) == 0)
        return false; // abort, and nothing recorded
    CHECK((ste >> 1 & 7) == 5);
    const uint64_t *cd = at_pa(ste & UINT64_C(0x000fffffffffffc0));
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
            uint64_t d = va >> 39 ? 0 : at_pa(table)[va >> (39 - 9 * level) & 511];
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

static void start(void)
{
    model_reset();
    boot(1);
    CHECK(smmu3_start(&io, nullptr, 0x3ff, 1, &smmu) == VX_OK);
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
    CHECK(!(model.regs[0x20 / 4] & 1u << 4)); // no ATS, nothing to check
    model_reset();
    model.idr0 |= 1u << 10;
    struct smmu3 *other;
    CHECK(smmu3_start(&io, nullptr, 0xff, 1, &other) == VX_OK);
    CHECK(model.regs[0x20 / 4] & 1u << 4);
}

static void test_bring_up(void)
{
    start();
    struct smmu3 *other;
    model.regs[0x20 / 4] = 1; // found enabled: left alone
    CHECK(smmu3_start(&io, nullptr, 0xff, 1, &other) == VX_UNSUPPORTED);
    CHECK(model.regs[0x20 / 4] == 1);
    model_reset();
    model.idr0 &= ~(1u << 1); // no stage 1: left aborting
    CHECK(smmu3_start(&io, nullptr, 0xff, 1, &other) == VX_UNSUPPORTED);
    CHECK(model.regs[0x44 / 4] & 1u << 20);
    model_reset();
    model.idr0 &= ~(3u << 27); // a linear table
    CHECK(smmu3_start(&io, nullptr, 0xff, 1, &other) == VX_OK);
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
    CHECK(smmu3_start(&io, nullptr, 0xff, 1, &other) == VX_OK);
    CHECK(model.regs[0x20 / 4] & 1);
    CHECK(smmu3_stop(other));
    CHECK(model.regs[0x20 / 4] == 0 && model.regs[0x50 / 4] == 0);
    CHECK(model.regs[0x44 / 4] & 1u << 20);
}

int main(void)
{
    test_translation();
    test_held();
    test_command_error();
    test_doorbell();
    test_backlog();
    test_bring_up();
    test_stop();
    return TEST_RESULT();
}
