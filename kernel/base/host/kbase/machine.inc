// SPDX-License-Identifier: BSD-2-Clause
// The host model of the machine, for the portable core's tests: an arena of
// physical memory, a three-level page table and a TLB that keeps whatever it
// has seen until it is flushed. Include once in a test program.
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/machine.h>
#include <kbase/space.h>
#include <rt/panic.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define HOST_MEMORY (UINT64_C(64) << 20)
#define HOST_TLB 512

static uint8_t *host_memory;
static _Thread_local unsigned host_core;
static unsigned host_published, host_synced, host_flushed_all;

static struct {
    bool used;
    uint64_t root, va, pte;
} host_tlb[HOST_TLB];
static unsigned host_tlb_next;

void panic_write(const char *text, size_t n)
{
    fwrite(text, 1, n, stderr);
}

void panic_halt(void)
{
    abort();
}

// What a test's machine has, and the last way it was told to stop: 1 reset,
// 2 off.
static uint32_t host_traps = 1u << VX_TRAP_RESET;
static int host_powered;

uint32_t machine_trap_functions(void)
{
    return host_traps;
}

static unsigned host_warmed; // warm boots a test asked for

uint32_t machine_warm_boot(struct domain *caller, const struct vx_warm_boot *req)
{
    (void)caller;
    (void)req;
    host_warmed++;
    return VX_OK;
}

void machine_power_down(bool off)
{
    host_powered = off ? 2 : 1;
}

// Device registers: pages of their own, made as they are asked for.
static struct {
    uint64_t pa;
    _Alignas(PAGE_SIZE) uint8_t bytes[PAGE_SIZE];
} device_pages[8];

void *machine_device_page(uint64_t pa)
{
    for (unsigned i = 0; i < 8; i++) {
        if (!device_pages[i].pa || device_pages[i].pa == pa) {
            device_pages[i].pa = pa;
            return device_pages[i].bytes;
        }
    }
    return nullptr;
}

void *machine_phys(uint64_t pa)
{
    if (pa >= HOST_MEMORY) {
        fprintf(stderr, "host machine: address %llx is not memory\n", (unsigned long long)pa);
        abort();
    }
    return host_memory + pa;
}

uint64_t machine_pa(const void *p)
{
    return (uint64_t)((const uint8_t *)p - host_memory);
}

unsigned machine_core(void)
{
    return host_core;
}

void machine_spin(void)
{
    sched_yield();
}

// An entry: the address, then bit 0 present, bits 1-3 access, 4-5 type, 6 user.
unsigned machine_pt_levels(void)
{
    return 3;
}

uint64_t machine_pte_table(uint64_t pa)
{
    return pa | 1;
}

uint64_t machine_pte_leaf(uint64_t pa, unsigned access, enum pt_type type, bool user)
{
    if ((access & PT_WRITE) && (access & PT_EXEC))
        panic("host machine: a writable and executable entry");
    return pa | 1 | (uint64_t)access << 1 | (uint64_t)type << 4 | (uint64_t)user << 6;
}

bool machine_pte_present(uint64_t pte)
{
    return pte & 1;
}

uint64_t machine_pte_address(uint64_t pte)
{
    return pte & ~UINT64_C(4095);
}

unsigned machine_pte_access(uint64_t pte)
{
    return pte >> 1 & 7;
}

enum pt_type machine_pte_type(uint64_t pte)
{
    return (enum pt_type)(pte >> 4 & 3);
}

void machine_pt_commit(void) {}

unsigned machine_pt_user_entries(void)
{
    return 512;
}

void machine_pt_root_init(uint64_t root)
{
    (void)root;
}

void machine_space_retire(struct space *space)
{
    machine_tlb_flush(space, 0, UINT64_MAX / PAGE_SIZE);
}

static void (*host_on_flush_all)(void);

void machine_flush_all_cores(void)
{
    host_flushed_all++;
    if (host_on_flush_all)
        host_on_flush_all();
    memset(host_tlb, 0, sizeof host_tlb);
}

uint64_t machine_ticks(void)
{
    return machine_now();
}

void machine_tlb_flush(struct space *space, uint64_t va, uint64_t pages)
{
    uint64_t root = space->pt.root;
    for (unsigned i = 0; i < HOST_TLB; i++) {
        if (host_tlb[i].used && host_tlb[i].root == root && host_tlb[i].va >= va &&
            host_tlb[i].va < va + pages * PAGE_SIZE)
            host_tlb[i].used = false;
    }
}

void machine_cache_flush(uint64_t pa)
{
    (void)pa;
}

void machine_code_publish(uint64_t pa)
{
    (void)pa;
    host_published++;
}

void machine_sync_cores(struct space *space)
{
    (void)space;
    host_synced++;
}

// What user code at `va` would reach: the TLB's entry, else the table's, which
// the TLB then keeps. 0 where it would fault.
[[maybe_unused]] static uint64_t host_translate(uint64_t root, uint64_t va, unsigned access)
{
    uint64_t page = va & ~UINT64_C(4095), pte = 0;
    for (unsigned i = 0; i < HOST_TLB; i++) {
        if (host_tlb[i].used && host_tlb[i].root == root && host_tlb[i].va == page)
            pte = host_tlb[i].pte;
    }
    if (!pte) {
        uint64_t table = root;
        for (int level = 0; level < 3; level++) {
            pte = ((uint64_t *)machine_phys(table))[va >> (30 - 9 * level) & 511];
            if (!(pte & 1))
                return 0;
            table = machine_pte_address(pte);
        }
        unsigned at = host_tlb_next++ % HOST_TLB;
        host_tlb[at].used = true;
        host_tlb[at].root = root;
        host_tlb[at].va = page;
        host_tlb[at].pte = pte;
    }
    if (access & ~machine_pte_access(pte))
        return 0;
    return machine_pte_address(pte) | (va & 4095);
}

// No entry a core may still hold reaches a frame that has been given back.
[[maybe_unused]] static bool host_tlb_sound(void)
{
    for (unsigned i = 0; i < HOST_TLB; i++) {
        if (!host_tlb[i].used)
            continue;
        enum frame_state state = frame_of(machine_pte_address(host_tlb[i].pte))->state;
        if (state != FRAME_USED)
            return false;
    }
    return true;
}

// Fresh physical memory under the allocator.
static void host_boot(void)
{
    if (!host_memory)
        host_memory = aligned_alloc(PAGE_SIZE, HOST_MEMORY);
    memset(host_memory, 0xA5, HOST_MEMORY);
    memset(host_tlb, 0, sizeof host_tlb);
    const struct memory_range ranges[] = {
        {.base = 0, .size = 3 << 20, .kind = MEMORY_FREE},
        {.base = 4 << 20, .size = HOST_MEMORY - (4 << 20), .kind = MEMORY_FREE},
    };
    if (!frame_init(ranges, 2))
        abort();
}

// ---- registers, time and cores ----

#include <kbase/thread.h>

// r[0] the number, r[1..6] the arguments, r[7] the status, r[8..11] the results,
// r[12] how often the call was rewound, r[13..15] entry, stack and argument.
uint64_t machine_reg_number(const struct user_regs *regs)
{
    return regs->r[0];
}

uint64_t machine_reg_arg(const struct user_regs *regs, unsigned i)
{
    return regs->r[1 + i];
}

void machine_reg_set_arg(struct user_regs *regs, unsigned i, uint64_t value)
{
    regs->r[1 + i] = value;
}

void machine_reg_result(struct user_regs *regs, uint32_t status, const uint64_t result[4])
{
    regs->r[7] = status;
    for (int i = 0; i < 4; i++)
        regs->r[8 + i] = result[i];
}

void machine_reg_rewind(struct user_regs *regs)
{
    regs->r[12]++;
}

// The debugger's view on the host: the model's r[] as struct vx_regs_arm64's x,
// with the stack and program counter where it keeps them.
void machine_reg_set_pc(struct user_regs *regs, uint64_t pc)
{
    regs->r[13] = pc;
}

uint64_t machine_reg_pc(const struct user_regs *regs)
{
    return regs->r[13];
}

uint64_t machine_reg_sp(const struct user_regs *regs)
{
    return regs->r[14];
}

size_t machine_regs_size(void)
{
    return sizeof(struct vx_regs_arm64);
}

void machine_regs_get(const struct user_regs *regs, uint64_t tls, void *out)
{
    struct vx_regs_arm64 *r = out;
    *r = (struct vx_regs_arm64){.sp = regs->r[14], .pc = regs->r[13], .tpidr = tls};
    memcpy(r->x, regs->r, 13 * sizeof regs->r[0]);
}

void machine_regs_set(struct user_regs *regs, uint64_t *tls, const void *in)
{
    const struct vx_regs_arm64 *r = in;
    memcpy(regs->r, r->x, 13 * sizeof regs->r[0]);
    regs->r[13] = r->pc <= VX_USER_HIGH ? r->pc : 0;
    regs->r[14] = r->sp <= VX_USER_HIGH ? r->sp : 0;
    *tls = r->tpidr <= VX_USER_HIGH ? r->tpidr : 0;
}

void machine_reg_init(struct user_regs *regs, uint64_t entry, uint64_t sp, uint64_t arg)
{
    memset(regs, 0, sizeof *regs);
    regs->r[13] = entry;
    regs->r[14] = sp;
    regs->r[15] = arg;
}

static uint64_t host_now = 1000000, host_timer[8];
static unsigned host_kicks[8];
static struct space *host_space[8];

uint64_t machine_now(void)
{
    return host_now;
}

void machine_timer_set(uint64_t ns)
{
    host_timer[host_core] = ns;
}

void machine_kick(unsigned core)
{
    if (core < 8)
        host_kicks[core]++;
}

void machine_space_switch(struct space *space)
{
    host_space[host_core] = space;
}

void machine_tls_load(uint64_t value)
{
    (void)value;
}

void machine_fp_init(void *area)
{
    memset(area, 0, FP_BYTES);
}

void machine_fp_save(void *area)
{
    (void)area;
}

void machine_fp_load(const void *area)
{
    (void)area;
}

// ---- wired lines ----

#define HOST_LINES 64 // of LINE_NUMBERS, so that there are numbers it has not

struct host_line {
    bool open, masked, in_service;
    uint32_t flags, core;
};
static struct host_line host_lines[HOST_LINES];

bool machine_line_valid(uint32_t number)
{
    return number >= 16 && number < HOST_LINES;
}

uint32_t machine_line_open(uint32_t number, uint32_t flags, unsigned core)
{
    host_lines[number] =
        (struct host_line){.open = true, .masked = true, .flags = flags, .core = core};
    return VX_OK;
}

void machine_line_mask(uint32_t number, bool masked)
{
    host_lines[number].masked = masked;
}

void machine_line_close(uint32_t number)
{
    host_lines[number] = (struct host_line){.masked = true};
}

uint32_t machine_line_steer(uint32_t number, unsigned core)
{
    if (host_lines[number].in_service)
        return VX_BUSY;
    host_lines[number].core = core;
    return VX_OK;
}

// ---- message interrupts ----

static struct host_msi {
    bool open;
    uint32_t requester, core;
} host_msi[MSI_SLOTS];
static uint32_t host_msi_slots = MSI_SLOTS;

uint32_t machine_msi_slots(void)
{
    return host_msi_slots;
}

static struct vx_vector host_vector(uint32_t slot, unsigned core)
{
    return (struct vx_vector){.address = 0x8090040, .data = slot, .core = core};
}

// Requesters of segment 9 have no way to raise one.
uint32_t machine_msi_open(uint32_t requester, uint32_t slot, unsigned core, struct vx_vector *out)
{
    if (requester >> 16 == 9)
        return VX_UNSUPPORTED;
    CHECK(!host_msi[slot].open);
    host_msi[slot] = (struct host_msi){true, requester, core};
    *out = host_vector(slot, core);
    return VX_OK;
}

uint32_t machine_msi_move(uint32_t slot, unsigned core, struct vx_vector *out)
{
    CHECK(host_msi[slot].open);
    host_msi[slot].core = core;
    *out = host_vector(slot, core);
    return VX_OK;
}

void machine_msi_close(uint32_t slot)
{
    CHECK(host_msi[slot].open);
    host_msi[slot].open = false;
}

// ---- I/O ports ----

static bool host_ports = true;

bool machine_has_ports(void)
{
    return host_ports;
}

bool machine_ports_kernel(uint32_t base, uint32_t count)
{
    return base < 0x3f9 && base + count > 0x3f8;
}

bool machine_dma_coherent(void)
{
    return true;
}

void machine_dma_barrier(void)
{
    atomic_thread_fence(memory_order_seq_cst);
}
