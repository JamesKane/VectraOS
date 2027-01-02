// SPDX-License-Identifier: BSD-2-Clause
// arm64 at EL1: PL011, GICv3, the virtual timer, translation tables, PSCI.
#include <abi/abi.h>
#include <handoff/watchdog.h>
#include <kbase/gic.h>
#include <kbase/line.h>
#include <kbase/asid.h>
#include <kbase/frame.h>
#include <kbase/space.h>
#include <kbase/syscall.h>
#include <kbase/trace.h>
#include <kernel/cpu.h>
#include <kernel/log.h>
#include <kernel/machine.h>
#include <stdatomic.h>
#include <rt/format.h>
#include <rt/inttypes.h>
#include <rt/panic.h>
#include <rt/string.h>

#include "cpu.h"
#include "its.h"
#include "early.h"

#define SYSREG_READ(name)                                                                          \
    ({                                                                                             \
        uint64_t v_;                                                                               \
        __asm__ volatile("mrs %0, " name : "=r"(v_));                                              \
        v_;                                                                                        \
    })
#define SYSREG_WRITE(name, value)                                                                  \
    __asm__ volatile("msr " name ", %0" : : "r"((uint64_t)(value)) : "memory")

static void isb(void)
{
    __asm__ volatile("isb" : : : "memory");
}

struct cpu {
    struct user_regs *regs; // of the running thread: start.S stores there
    uint64_t stack;
    unsigned index;
    uint64_t affinity;          // MPIDR's
    volatile uint32_t *redist;  // this core's frame
    struct space *space;        // loaded, or null
    _Atomic uint64_t requested; // full flushes asked of this core
    _Atomic uint64_t done;
};
static_assert(offsetof(struct cpu, regs) == CPU_REGS && offsetof(struct cpu, stack) == CPU_STACK);

static struct cpu cpus[VX_CORES_MAX];
static unsigned running = 1;

static volatile uint32_t *uart;
static bool psci_hvc, has_psci;
static uint64_t kernel_region, kernel_root, counter_hz;
static volatile uint32_t *gicd;
static uint32_t gic_inputs;   // INTIDs below this exist
static bool spi_stays_active; // erratum 2941627
static alignas(4096) uint64_t empty_root[512];
// SBSA generic watchdog: the control frame. Writing the offset restarts it, which
// also serves where the refresh frame does not (CIX Sky1).
static volatile uint32_t *watchdog;
static uint32_t watchdog_ticks;

static struct cpu *here(void)
{
    return (struct cpu *)SYSREG_READ("tpidr_el1");
}

void machine_cpu_init(unsigned index)
{
    struct cpu *c = &cpus[index];
    c->index = index;
    c->affinity = SYSREG_READ("mpidr_el1") & UINT64_C(0xFF00FFFFFF);
    SYSREG_WRITE("tpidr_el1", c);
    isb();
}

uint32_t machine_asids(void)
{
    return (SYSREG_READ("id_aa64mmfr0_el1") >> 4 & 15) == 2 ? 1u << 16 : 1u << 8;
}

unsigned machine_core(void)
{
    return here()->index;
}

// ---- console and power ----

void machine_console_init(const struct bootinfo *info)
{
    has_psci = info->has_psci;
    psci_hvc = info->psci_hvc;
    kernel_region = info->kernel_region;
    counter_hz = info->counter_hz;
    if (info->console.kind == CONSOLE_PL011)
        uart = (volatile uint32_t *)(DIRECT_BASE + info->console.base);
}

void machine_console_write(const char *text, size_t n)
{
    enum { FLAGS = 0x18 / 4, FULL = 1 << 5 };
    if (!uart)
        return;
    for (size_t i = 0; i < n; i++) {
        while (uart[FLAGS] & FULL) {
        }
        uart[0] = (uint8_t)text[i];
    }
}

static int64_t psci(uint64_t function, uint64_t a, uint64_t b, uint64_t c)
{
    register uint64_t x0 __asm__("x0") = function;
    register uint64_t x1 __asm__("x1") = a;
    register uint64_t x2 __asm__("x2") = b;
    register uint64_t x3 __asm__("x3") = c;
    if (psci_hvc)
        __asm__ volatile("hvc #0" : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3) : : "memory");
    else
        __asm__ volatile("smc #0" : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3) : : "memory");
    return (int64_t)x0;
}

bool machine_can_off(void)
{
    return has_psci;
}

static void others_off(void);

void machine_off(void)
{
    if (has_psci) {
        others_off();
        psci(0x84000008, 0, 0, 0); // SYSTEM_OFF
    }
    for (;;)
        __asm__ volatile("wfi");
}

[[noreturn]] void kernel_exception(uint64_t vector, uint64_t syndrome, uint64_t address,
                                   uint64_t fault);

void kernel_exception(uint64_t vector, uint64_t syndrome, uint64_t address, uint64_t fault)
{
    panic("exception %" VX_PRIu64 ", syndrome %" VX_PRIx64 " at %" VX_PRIx64
          ", address %" VX_PRIx64,
          vector, syndrome, address, fault);
}

bool machine_random(uint64_t *out)
{
    if (!(SYSREG_READ("id_aa64isar0_el1") >> 60))
        return false; // no FEAT_RNG
    for (int i = 0; i < 16; i++) {
        uint64_t ok;
        __asm__ volatile("mrs %0, s3_3_c2_c4_0\n\tcset %1, ne" : "=r"(*out), "=r"(ok) : : "cc");
        if (ok)
            return true;
    }
    return false;
}

static _Atomic bool stopping;
// A reset or power off is coming: a halted core is to turn itself off.
static _Atomic bool going_off;

void machine_halt_in_panic(void)
{
    extern uint64_t panic_owner; // start.S: whose the panic stack is
    // Released and parked in one step: nothing is written to the stack after.
    // Parked, it goes off with the others (CPU_OFF) when asked.
    __asm__ volatile("cmp %1, %2\n\t"
                     "b.ne 1f\n\t"
                     "stlr xzr, [%0]\n"
                     "1: ldarb w9, [%3]\n\t"
                     "cbnz w9, 2f\n\t"
                     "wfi\n\t"
                     "b 1b\n"
                     "2: mov x0, #0x0002\n\t"
                     "movk x0, #0x8400, lsl #16\n\t" // CPU_OFF
                     "cbnz %w4, 3f\n\t"
                     "smc #0\n\t"
                     "b 4f\n"
                     "3: hvc #0\n"
                     "4: wfi\n\t" // it failed
                     "b 4b"
                     :
                     : "r"(&panic_owner), "r"(panic_owner), "r"(SYSREG_READ("mpidr_el1")),
                       "r"(&going_off), "r"((unsigned)psci_hvc)
                     : "x0", "x1", "x2", "x3", "x9", "cc", "memory");
    __builtin_unreachable();
}

static void gic_down(void);

// Off, for a reset: nothing of this core is wanted again. Returns only if the
// firmware refused.
static void core_off(void)
{
    // The interrupt that woke it is still pending, and would wake it again.
    gic_down();
    psci(0x84000002, 0, 0, 0); // CPU_OFF
}

// A halted core sleeps, and goes off when a reset or power off asks (others_off
// wakes it with an interrupt it never takes).
void machine_halt(void)
{
    for (bool tried = false;;) {
        if (atomic_load(&going_off) && !tried) {
            tried = true;
            core_off();
        }
        __asm__ volatile("wfi");
    }
}

static _Atomic unsigned parked; // cores halted for a stop
// A warm boot: a parked core goes off, and the boot core waits for the jump.
static _Atomic bool warming;
static const struct warm_jump *_Atomic go;
static _Atomic bool taken; // core 0 has it
// Cores asked to start, whether or not they answered in time: one that arrives
// late runs the old kernel's text and must be off before the copy.
static unsigned started = 1;

static void watchdog_arm(void);
[[noreturn]] static void jump(const struct warm_jump *j);

void machine_park_if_stopped(void)
{
    if (!atomic_load(&stopping))
        return;
    atomic_fetch_add(&parked, 1);
    if (atomic_load(&warming)) {
        gic_down();
        if (!machine_core()) {
            uint64_t until = machine_now() + 2'000'000'000;
            const struct warm_jump *j;
            while (!(j = atomic_load(&go))) {
                if (machine_now() > until)
                    machine_reset();
            }
            atomic_store(&taken, true);
            jump(j);
        }
        psci(0x84000002, 0, 0, 0); // CPU_OFF: back only if it failed
    }
    machine_halt();
}

static bool warm_reset;

void machine_reset_keeps_memory(void)
{
    warm_reset = true;
}

void machine_reset(void)
{
    if (has_psci) {
        others_off();
        if (warm_reset) // type 0: SYSTEM_WARM_RESET; back only if refused
            psci(0x84000012, 0, 0, 0);
        psci(0x84000009, 0, 0, 0); // SYSTEM_RESET
    }
    for (;;) // not machine_halt: this core is not to go off
        __asm__ volatile("wfi");
}

static size_t data_line(void)
{
    return 4u << (SYSREG_READ("ctr_el0") >> 16 & 15);
}

void machine_clean(const void *p, size_t n)
{
    size_t line = data_line();
    for (uintptr_t at = (uintptr_t)p & ~(line - 1); at < (uintptr_t)p + n; at += line)
        __asm__ volatile("dc cvac, %0" : : "r"(at) : "memory");
    __asm__ volatile("dsb sy" : : : "memory");
}

// ---- time ----

static uint64_t counter(void)
{
    isb();
    return SYSREG_READ("cntvct_el0");
}

uint64_t machine_ticks(void)
{
    return counter();
}

uint64_t machine_now(void)
{
    uint64_t c = counter();
    return c / counter_hz * UINT64_C(1000000000) +
           c % counter_hz * UINT64_C(1000000000) / counter_hz;
}

void machine_timer_set(uint64_t ns)
{
    if (ns == UINT64_MAX) {
        SYSREG_WRITE("cntv_ctl_el0", 0);
    } else {
        uint64_t s = ns / 1000000000, rest = ns % 1000000000;
        SYSREG_WRITE("cntv_cval_el0", s * counter_hz + rest * counter_hz / 1000000000 + 1);
        SYSREG_WRITE("cntv_ctl_el0", 1);
    }
    isb();
}

// ---- the interrupt controller ----

enum {
    // The distributor's registers, as 32-bit words; the shared inputs from 32 up.
    GICD_CTLR = 0,
    GICD_TYPER = 0x4 / 4,
    GICD_IIDR = 0x8 / 4,
    GICD_IGROUPR = 0x80 / 4,
    GICD_ISENABLER = 0x100 / 4,
    GICD_ICENABLER = 0x180 / 4,
    GICD_ICPENDR = 0x280 / 4,
    GICD_ICACTIVER = 0x380 / 4,
    GICD_IPRIORITYR = 0x400, // bytes
    GICD_ICFGR = 0xc00 / 4,
    GICD_IROUTER = 0x6000 / 4, // two words an input
    FIRST_SPI = 32,
    GICR_TYPER = 0x8 / 4,
    GICR_WAKER = 0x14 / 4,
    SGI_FRAME = 0x10000 / 4, // in the redistributor
    GICR_GROUP = 0x80 / 4,
    GICR_ENABLE = 0x100 / 4,
    GICR_PRIORITY = 0x400,
    TIMER_PPI = 27,
    SGI_KICK = 1,
    SGI_FLUSH = 2,
    SGI_STOP = 3,
};

bool machine_map_devices(const struct bootinfo *info, bool (*map)(uint64_t pa, uint64_t size))
{
    if (info->watchdog_control) {
        if (!map(info->watchdog_control, PAGE_SIZE))
            return false;
        watchdog = (volatile uint32_t *)(DIRECT_BASE + info->watchdog_control);
        if (watchdog[WATCHDOG_IIDR / 4] >> 16 & 0xf)
            watchdog[WATCHDOG_WOR_HIGH / 4] = 0;
        watchdog_ticks = watchdog_stage_ticks(info->counter_hz);
    }
    if (info->its && !map(info->its, 0x20000))
        return false;
    return map(info->gicd, 0x10000) && map(info->gicr, info->gicr_length);
}

// Returns when what was disabled can no longer arrive.
static void gic_wait(void)
{
    while (gicd[GICD_CTLR] & 1u << 31) {
    }
}

bool machine_dma_coherent(void)
{
    return false;
}

void machine_dma_barrier(void)
{
    __asm__ volatile("dsb sy" ::: "memory");
}

bool machine_has_ports(void)
{
    return false;
}

bool machine_ports_kernel(uint32_t, uint32_t)
{
    return true;
}

// The kernel's own inputs, and the period it polls at.
static uint64_t kernel_lines[1024 / 64];
static uint64_t poll_ns;

static bool kernel_line(uint32_t number)
{
    return number < 1024 && kernel_lines[number / 64] >> number % 64 & 1;
}

bool machine_line_valid(uint32_t number)
{
    return number >= FIRST_SPI && number < gic_inputs && !kernel_line(number);
}

void machine_line_mask(uint32_t number, bool masked)
{
    gicd[(masked ? GICD_ICENABLER : GICD_ISENABLER) + number / 32] = 1u << number % 32;
    if (masked)
        gic_wait();
}

uint32_t machine_line_steer(uint32_t number, unsigned core)
{
    uint64_t a = cpus[core].affinity;
    gicd[GICD_IROUTER + 2 * number] = (uint32_t)(a & 0xFFFFFF);
    gicd[GICD_IROUTER + 2 * number + 1] = (uint32_t)(a >> 32 & 0xFF);
    return VX_OK;
}

// The controller has no polarity: the wiring to it has inverted a low line.
uint32_t machine_line_open(uint32_t number, uint32_t flags, unsigned core)
{
    machine_line_mask(number, true);
    gicd[GICD_IGROUPR + number / 32] |= 1u << number % 32;
    ((volatile uint8_t *)gicd)[GICD_IPRIORITYR + number] = 0x80;
    uint32_t edge = 2u << number % 16 * 2, config = gicd[GICD_ICFGR + number / 16];
    gicd[GICD_ICFGR + number / 16] = flags & VX_LINE_LEVEL ? config & ~edge : config | edge;
    (void)machine_line_steer(number, core);
    gicd[GICD_ICPENDR + number / 32] = 1u << number % 32;
    return VX_OK;
}

void machine_line_close(uint32_t number)
{
    machine_line_mask(number, true);
}

bool machine_kernel_line(uint32_t number)
{
    if (kernel_line(number))
        return true; // one input serves two causes
    if (!machine_line_valid(number))
        return false;
    (void)machine_line_open(number, 0, 0);
    kernel_lines[number / 64] |= UINT64_C(1) << number % 64;
    machine_line_mask(number, false);
    return true;
}

void machine_poll_every(uint64_t ns)
{
    poll_ns = ns;
    sched_keep_ticking(ns);
}

volatile uint32_t *gic_redistributor(void)
{
    return here()->redist;
}

uint64_t gic_take(void)
{
    return SYSREG_READ("icc_iar1_el1") & 0xffffff;
}

void gic_end(uint64_t id)
{
    SYSREG_WRITE("icc_eoir1_el1", id);
    if (spi_stays_active && id >= FIRST_SPI && id < 1020) {
        __asm__ volatile("dsb sy" : : : "memory");
        gicd[GICD_ICACTIVER + id / 32] = 1u << id % 32;
    }
}

static void gic_start(const struct bootinfo *info, struct cpu *c)
{
    gicd = (volatile uint32_t *)(DIRECT_BASE + info->gicd);
    if (c->index == 0) {
        gicd[GICD_CTLR] |= 1u << 4; // affinity routing
        gicd[GICD_CTLR] |= 1u << 1; // group 1
        uint32_t inputs = ((gicd[GICD_TYPER] & 31) + 1) * 32;
        gic_inputs = inputs < 1020 ? inputs : 1020;
        spi_stays_active = gic700_spi_stays_active(gicd[GICD_IIDR]);
        // What firmware left enabled is nobody's.
        for (uint32_t i = FIRST_SPI; i < inputs; i += 32)
            gicd[GICD_ICENABLER + i / 32] = UINT32_MAX;
        gic_wait();
    }
    uint64_t want = (c->affinity & 0xFFFFFF) | (c->affinity >> 8 & UINT64_C(0xFF000000));
    // A frame's own TYPER says how far the next one is.
    for (uint64_t at = 0; at + 0x20000 <= info->gicr_length;) {
        volatile uint32_t *r = (volatile uint32_t *)(DIRECT_BASE + info->gicr + at);
        uint64_t type = (uint64_t)r[GICR_TYPER] | (uint64_t)r[GICR_TYPER + 1] << 32;
        if (type >> 32 == want) {
            c->redist = r;
            break;
        }
        if (type & 1u << 4) // the last
            break;
        at += gicr_stride(type);
    }
    if (!c->redist)
        panic("no redistributor for core %u", c->index);
    volatile uint32_t *r = c->redist;
    r[GICR_WAKER] &= ~(1u << 1);
    while (r[GICR_WAKER] & 1u << 2) {
    }
    uint32_t mine = 1u << TIMER_PPI | 1u << SGI_KICK | 1u << SGI_FLUSH | 1u << SGI_STOP;
    r[SGI_FRAME + GICR_GROUP] |= mine;
    volatile uint8_t *priority = (volatile uint8_t *)(r + SGI_FRAME) + GICR_PRIORITY;
    priority[TIMER_PPI] = priority[SGI_KICK] = priority[SGI_FLUSH] = 0x80;
    priority[SGI_STOP] = 0x80;
    r[SGI_FRAME + GICR_ENABLE] = mine;

    SYSREG_WRITE("icc_sre_el1", SYSREG_READ("icc_sre_el1") | 1);
    isb();
    SYSREG_WRITE("icc_pmr_el1", 0xff);
    SYSREG_WRITE("icc_igrpen1_el1", 1);
    isb();
    its_core_start(c->index, c->redist); // the boot core's comes with its_init
}

static void send(unsigned core, unsigned sgi)
{
    uint64_t a = cpus[core].affinity;
    uint64_t value = (uint64_t)sgi << 24 | (a >> 8 & 0xFF) << 16 | (a >> 16 & 0xFF) << 32 |
                     (a >> 32 & 0xFF) << 48 | UINT64_C(1) << (a & 15) | (a >> 4 & 15) << 44;
    __asm__ volatile("dsb ishst" : : : "memory");
    SYSREG_WRITE("icc_sgi1r_el1", value);
    isb();
}

void machine_stop_others(void)
{
    atomic_store(&stopping, true);
    for (unsigned i = 0; i < running; i++) {
        if (i != machine_core())
            send(i, SGI_STOP);
    }
    // Waited for, so that no driver writes its device after the quiesce list;
    // bounded, for a core that cannot answer.
    uint64_t until = machine_now() + 10'000'000;
    for (uint32_t turn = 0;
         turn < 1u << 26 && atomic_load(&parked) + 1 < running && machine_now() < until; turn++) {
    }
}

// Before SYSTEM_RESET or SYSTEM_OFF, every other core off: the Sky1's firmware
// must not be asked while it is still taking one down. Bounded, so that a panic
// cannot hang here: a core that does not answer is left on.
static void others_off(void)
{
    // Once a core: a fault in here comes back through the panic.
    static _Atomic uint64_t tried[VX_CORES_MAX / 64 + 1];
    unsigned me = machine_core();
    if (atomic_fetch_or(&tried[me / 64], UINT64_C(1) << me % 64) >> me % 64 & 1 || started < 2)
        return;
    if (!atomic_load(&stopping))
        machine_stop_others();
    atomic_store(&going_off, true);
    for (unsigned i = 0; i < started; i++) {
        if (i != me && i < running)
            send(i, SGI_STOP);
    }
    uint64_t until = machine_now() + 200'000'000;
    unsigned off = 0;
    for (unsigned i = 0; i < started; i++) {
        if (i == me)
            continue;
        // AFFINITY_INFO: 1 once the core is off.
        bool gone;
        while (!(gone = psci(0xC4000004, cpus[i].affinity, 0, 0) == 1) && machine_now() < until) {
        }
        off += gone;
    }
    char said[64];
    int n = vx_snprintf(said, sizeof said, "vectra: %u of %u other cores off\n", off, started - 1);
    machine_console_write(said, (size_t)n);
}

// ---- warm boot ----

// This core's part of the interrupt controller, left as after a reset: nothing
// enabled, pending or active, and no priority still held by a handler.
static void gic_down(void)
{
    SYSREG_WRITE("cntv_ctl_el0", 0);
    SYSREG_WRITE("icc_igrpen1_el1", 0);
    volatile uint32_t *r = here()->redist + SGI_FRAME;
    r[GICR_ENABLE + 0x80 / 4] = UINT32_MAX;  // ICENABLER0
    r[GICR_ENABLE + 0x180 / 4] = UINT32_MAX; // ICPENDR0
    r[GICR_ENABLE + 0x280 / 4] = UINT32_MAX; // ICACTIVER0
    unsigned bits = (unsigned)(SYSREG_READ("icc_ctlr_el1") >> 8 & 7) + 1;
    SYSREG_WRITE("icc_ap1r0_el1", 0);
    if (bits > 5)
        SYSREG_WRITE("s3_0_c12_c9_1", 0); // ICC_AP1R1_EL1
    if (bits > 6) {
        SYSREG_WRITE("s3_0_c12_c9_2", 0);
        SYSREG_WRITE("s3_0_c12_c9_3", 0);
    }
    isb();
}

// The copying code has these as numbers.
static_assert(KERNEL_REGION_SIZE == 0x800000 && KERNEL_REGION_PANIC == 0x7f0000);
extern const char warm_code_start[], warm_code_end[];
[[noreturn]] void machine_warm_enter(uint64_t from, uint64_t length, uint64_t region,
                                     uint64_t entry, uint64_t info, uint64_t code, uint64_t root);

bool machine_warm_prepare(struct warm_jump *j, const struct bootinfo *info)
{
    if (!its_can_stop()) {
        klog("vectra: warm boot: a redistributor cannot turn LPIs off\n");
        return false;
    }
    if (!has_psci)
        return false;
    uint64_t code = frame_alloc(0), root = frame_alloc(0);
    if (!code || !root) {
        if (code)
            frame_free(code, 0);
        if (root)
            frame_free(root, 0);
        return false;
    }
    memcpy(machine_phys(code), warm_code_start, (size_t)(warm_code_end - warm_code_start));
    machine_code_publish(code);
    // It runs on with the MMU and caches off: to the point of coherency.
    machine_cache_flush(code);
    // An identity map of every GiB that holds memory, in blocks, executable at
    // EL1: what the copy runs on once the old kernel's tables may go.
    uint64_t *table = machine_phys(root);
    const struct memory_range *r = machine_phys(info->ranges);
    const uint64_t block = 1 | 1u << 10 | 3u << 8 | UINT64_C(1) << 54; // normal, UXN
    for (uint32_t i = 0; i < info->range_count; i++) {
        if (r[i].kind == MEMORY_MMIO || r[i].kind == MEMORY_RESERVED || !r[i].size)
            continue;
        for (uint64_t g = r[i].base >> 30; g <= (r[i].base + r[i].size - 1) >> 30 && g < 512; g++)
            table[g] = g << 30 | block;
    }
    machine_clean(table, PAGE_SIZE);
    j->code = code;
    j->root = root;
    j->frames[0] = code;
    j->frames[1] = root;
    j->n_frames = 2;
    return true;
}

void machine_warm_release(struct warm_jump *j)
{
    for (uint32_t i = 0; i < j->n_frames; i++)
        frame_free(j->frames[i], 0);
    j->n_frames = 0;
}

void machine_warm_stop(void)
{
    atomic_store(&warming, true);
    machine_stop_others();
}

// On the boot core, every interrupt masked.
static void jump(const struct warm_jump *j)
{
    uint64_t until = machine_now() + 1'000'000'000;
    for (unsigned i = 1; i < started; i++) {
        // AFFINITY_INFO: 1 once the core is off.
        while (psci(0xC4000004, cpus[i].affinity, 0, 0) != 1) {
            if (machine_now() > until)
                machine_reset();
        }
    }
    gic_down();
    for (uint32_t i = FIRST_SPI; i < gic_inputs; i += 32) {
        gicd[GICD_ICENABLER + i / 32] = UINT32_MAX;
        gicd[GICD_ICPENDR + i / 32] = UINT32_MAX;
        gicd[GICD_ICACTIVER + i / 32] = UINT32_MAX;
    }
    gic_wait();
    if (!its_stop())
        machine_reset();
    watchdog_arm();
    machine_warm_enter(j->from, j->length, j->region, j->entry, j->info, j->code, j->root);
}

void machine_warm_jump(const struct warm_jump *j)
{
    if (!machine_core())
        jump(j);
    gic_down();
    atomic_store(&go, j);
    // Not off before core 0 has it: one that never parked would leave nobody to
    // jump or to reset.
    uint64_t until = machine_now() + 2'000'000'000;
    while (!atomic_load(&taken)) {
        if (machine_now() > until)
            machine_reset();
    }
    psci(0x84000002, 0, 0, 0); // CPU_OFF
    machine_halt();            // the boot core finds this one on, and resets
}

bool machine_watchdog_present(void)
{
    return watchdog;
}

void machine_watchdog_refresh(void)
{
    if (watchdog)
        watchdog[WATCHDOG_WOR / 4] = watchdog_ticks;
}

// For the kernel a warm boot enters, whether or not this one was given an armed
// one: the offset first, so that it is never enabled with another's.
static void watchdog_arm(void)
{
    machine_watchdog_refresh();
    if (watchdog)
        watchdog[WATCHDOG_WCS / 4] = WATCHDOG_WCS_ENABLE;
}

void machine_kick(unsigned core)
{
    if (core < running && core != machine_core())
        send(core, SGI_KICK);
}

// ---- translations ----

// Answers the flushes asked of this core. Its root becomes the empty one until
// it enters a thread again.
static void serve(struct cpu *c)
{
    uint64_t r = atomic_load(&c->requested);
    if (r == atomic_load(&c->done))
        return;
    SYSREG_WRITE("ttbr0_el1", (uintptr_t)empty_root + kernel_region - KERNEL_BASE_ARM64);
    isb();
    c->space = nullptr;
    __asm__ volatile("tlbi vmalle1\n\tdsb nsh\n\tisb" : : : "memory");
    atomic_store(&c->done, r);
}

void machine_spin(void);
void machine_flush_all_cores(void)
{
    struct cpu *self = here();
    uint32_t want[VX_CORES_MAX]; // the low half is enough to compare
    for (unsigned i = 0; i < running; i++) {
        want[i] = (uint32_t)atomic_fetch_add(&cpus[i].requested, 1) + 1;
        if (i != self->index)
            send(i, SGI_FLUSH);
    }
    machine_spin(); // serves, parks on a warm stop, yields
    for (unsigned i = 0; i < running; i++) {
        while ((int32_t)((uint32_t)atomic_load(&cpus[i].done) - want[i]) < 0)
            serve(self);
    }
}

void machine_spin(void)
{
    machine_park_if_stopped();
    serve(here());
    __asm__ volatile("yield");
}

void machine_space_switch(struct space *space)
{
    struct cpu *c = here();
    uint64_t ttbr;
    if (!space) {
        ttbr = (uintptr_t)empty_root + kernel_region - KERNEL_BASE_ARM64;
    } else {
        uint16_t asid = asid_get(&space->asid);
        ttbr = space->pt.root | (uint64_t)asid << 48;
    }
    c->space = space;
    SYSREG_WRITE("ttbr0_el1", ttbr);
    isb();
}

// Every id's entries: a space whose id ran out may still run on other cores.
static void flush_ids(uint64_t va, uint64_t pages)
{
    if (pages > 512) {
        __asm__ volatile("tlbi vmalle1is");
    } else {
        for (uint64_t i = 0; i < pages; i++)
            __asm__ volatile("tlbi vaale1is, %0" : : "r"((va + i * PAGE_SIZE) >> 12) : "memory");
    }
}

void machine_space_retire(struct space *space)
{
    __asm__ volatile("dsb ishst" : : : "memory");
    uint16_t asid;
    switch (asid_flush_for(atomic_load(&space->asid), &asid)) {
    case ASID_FLUSH_NONE:
        return;
    case ASID_FLUSH_ID:
        __asm__ volatile("tlbi aside1is, %0" : : "r"((uint64_t)asid << 48) : "memory");
        break;
    case ASID_FLUSH_ALL:
        __asm__ volatile("tlbi vmalle1is");
        break;
    }
    __asm__ volatile("dsb ish\n\tisb" : : : "memory");
}

void machine_tlb_flush(struct space *space, uint64_t va, uint64_t pages)
{
    __asm__ volatile("dsb ishst" : : : "memory");
    // After the entry's change: an id given since holds no old translation.
    uint16_t id;
    enum asid_flush what = asid_flush_for(atomic_load(&space->asid), &id);
    if (what == ASID_FLUSH_NONE)
        return;
    uint64_t asid = id;
    if (what == ASID_FLUSH_ALL) {
        flush_ids(va, pages);
    } else if (pages > 512) {
        __asm__ volatile("tlbi aside1is, %0" : : "r"(asid << 48) : "memory");
    } else {
        for (uint64_t i = 0; i < pages; i++) {
            uint64_t page = asid << 48 | (va + i * PAGE_SIZE) >> 12;
            __asm__ volatile("tlbi vale1is, %0" : : "r"(page) : "memory");
        }
    }
    __asm__ volatile("dsb ish\n\tisb" : : : "memory");
}

// ---- entry and exit ----

void machine_return(const struct user_regs *regs, uint64_t stack);
void fp_save(void *area);
void fp_load(const void *area);

void machine_fp_init(void *area)
{
    memset(area, 0, FP_BYTES);
}

void machine_fp_save(void *area)
{
    fp_save(area);
}

void machine_fp_load(const void *area)
{
    fp_load(area);
}

void machine_tls_load(uint64_t value)
{
    SYSREG_WRITE("tpidr_el0", value);
}

// r[0..30] are x0-x30, then sp, pc and pstate.
enum { REG_SP = 31, REG_PC, REG_PSTATE };

uint64_t machine_reg_number(const struct user_regs *regs)
{
    return regs->r[8];
}

uint64_t machine_reg_arg(const struct user_regs *regs, unsigned i)
{
    return regs->r[i];
}

void machine_reg_set_arg(struct user_regs *regs, unsigned i, uint64_t value)
{
    regs->r[i] = value;
}

void machine_reg_result(struct user_regs *regs, uint32_t status, const uint64_t result[4])
{
    regs->r[0] = status;
    for (int i = 0; i < 4; i++)
        regs->r[1 + i] = result[i];
}

void machine_reg_rewind(struct user_regs *regs)
{
    regs->r[REG_PC] -= 4;
}

void machine_reg_init(struct user_regs *regs, uint64_t entry, uint64_t sp, uint64_t arg)
{
    memset(regs, 0, sizeof *regs);
    regs->r[0] = arg;
    regs->r[REG_PC] = entry;
    regs->r[REG_SP] = sp;
}

void machine_reg_set_pc(struct user_regs *regs, uint64_t pc)
{
    regs->r[REG_PC] = pc;
}

uint64_t machine_reg_pc(const struct user_regs *regs)
{
    return regs->r[REG_PC];
}

uint64_t machine_reg_sp(const struct user_regs *regs)
{
    return regs->r[REG_SP];
}

// The program's condition flags and a few harmless bits (M01-4 §4.1).
#define PSTATE_USER (UINT64_C(0xF0000000) | 1u << 24 | 1u << 12 | 1u << 25 | 3u << 10)

size_t machine_regs_size(void)
{
    return sizeof(struct vx_regs_arm64);
}

void machine_regs_get(const struct user_regs *regs, uint64_t tls, void *out)
{
    struct vx_regs_arm64 *r = out;
    memcpy(r->x, regs->r, sizeof r->x);
    r->sp = regs->r[REG_SP];
    r->pc = regs->r[REG_PC];
    r->pstate = regs->r[REG_PSTATE] & PSTATE_USER;
    r->tpidr = tls;
}

static uint64_t user_or_zero(uint64_t a)
{
    return a <= VX_USER_HIGH ? a : 0;
}

void machine_regs_set(struct user_regs *regs, uint64_t *tls, const void *in)
{
    const struct vx_regs_arm64 *r = in;
    memcpy(regs->r, r->x, sizeof r->x);
    regs->r[REG_SP] = user_or_zero(r->sp);
    regs->r[REG_PC] = user_or_zero(r->pc);
    regs->r[REG_PSTATE] = r->pstate & PSTATE_USER;
    *tls = user_or_zero(r->tpidr);
}

void machine_enter(struct thread *t)
{
    struct cpu *c = here();
    // A flush asked while we chose: it unloaded the root.
    serve(c);
    if (c->space != &t->domain->space)
        machine_space_switch(&t->domain->space);
    // Only the condition flags and a few harmless bits are the program's
    // (M01-4 §4.1): user mode, interrupts on.
    t->regs.r[REG_PSTATE] &= PSTATE_USER;
    c->regs = &t->regs;
    machine_return(&t->regs, c->stack);
    __builtin_unreachable();
}

[[noreturn]] void trap_user_sync(uint64_t syndrome, uint64_t address);
[[noreturn]] void trap_user_irq(void);

void trap_user_sync(uint64_t syndrome, uint64_t address)
{
    kernel_entered();
    struct cpu *c = here();
    struct user_regs *regs = c->regs;
    unsigned class = syndrome >> 26;
    if (class == 0x15 && !(syndrome & 0xFFFF)) {
        syscall();
    } else if (class == 0x24 || class == 0x20) { // data and instruction aborts
        unsigned status = syndrome & 0x3F;
        unsigned access = class == 0x20        ? VX_MAP_EXEC
                          : syndrome & 1u << 6 ? VX_MAP_WRITE
                                               : VX_MAP_READ;
        // Translation, access-flag and permission faults are the memory
        // system's; anything else is the program's error.
        bool paging = status >= 4 && status <= 15;
        sched_current()->syndrome[0] = syndrome;
        sched_current()->syndrome[1] = 0;
        thread_fault(address, paging ? access : 0, regs->r[REG_PC]);
    } else {
        sched_current()->syndrome[0] = syndrome;
        sched_current()->syndrome[1] = address;
        thread_fault(regs->r[REG_PC], 0, regs->r[REG_PC]);
    }
    kernel_run();
}

static void interrupt(void)
{
    uint64_t id = gic_take();
    if (id >= ITS_FIRST_LPI && id < ITS_FIRST_LPI + MSI_SLOTS) {
        trace_event(TRACE_IRQ, 0, id, 0);
        line_message_arrived((uint32_t)id - ITS_FIRST_LPI);
        gic_end(id);
        return;
    }
    if (id >= 1020)
        return;
    trace_event(TRACE_IRQ, 0, id, 0);
    if (id == TIMER_PPI) {
        SYSREG_WRITE("cntv_ctl_el0", 0);
        sched_timer();
        if (poll_ns && !machine_core())
            machine_iommu_interrupt(0);
    } else if (id == SGI_STOP) {
        SYSREG_WRITE("icc_eoir1_el1", id);
        machine_park_if_stopped();
        return;
    } else if (id == SGI_FLUSH) {
        serve(here());
    } else if (id >= FIRST_SPI) {
        if (kernel_line((uint32_t)id))
            machine_iommu_interrupt((uint32_t)id);
        else
            line_arrived((uint32_t)id);
    }
    gic_end(id);
}

void trap_user_irq(void)
{
    kernel_entered();
    interrupt();
    kernel_run();
}

void machine_idle(void)
{
    // wfi wakes for a masked interrupt, which is then taken by hand.
    __asm__ volatile("dsb sy\n\twfi\n\tisb" : : : "memory");
    interrupt();
}

// ---- core start ----

struct start {
    uint64_t ttbr0, ttbr1, mair, tcr, stack, index, to_physical;
};

static struct start starts[VX_CORES_MAX];
static _Atomic uint32_t claim[VX_CORES_MAX]; // 0 waiting, 1 came, 2 given up

extern const char secondary_entry[];
void secondary_start(uint64_t index);

void secondary_start(uint64_t index)
{
    uint32_t waiting = 0;
    machine_cpu_init((unsigned)index);
    if (!atomic_compare_exchange_strong(&claim[index], &waiting, 1)) {
        for (;;)
            __asm__ volatile("wfi");
    }
    kernel_secondary((unsigned)index);
}

void machine_core_start(const struct bootinfo *info, unsigned index, uint64_t stack)
{
    struct cpu *c = &cpus[index];
    c->stack = stack;
    // FP for user and for saving it; privileged access never is on.
    SYSREG_WRITE("cpacr_el1", UINT64_C(3) << 20);
    SYSREG_WRITE("sctlr_el1", SYSREG_READ("sctlr_el1") & ~(UINT64_C(1) << 23));
    isb();
    __asm__ volatile(".arch_extension pan\n\tmsr pan, #1");
    // Firmware leaves PMCR_EL0.LP set on the Sky1, and a 64-bit counter then
    // never overflows from a 32-bit reload: written whole, all off but LC. Only
    // where there is an architected PMU (PMUVer neither 0 nor 15).
    uint64_t pmu = SYSREG_READ("id_aa64dfr0_el1") >> 8 & 15;
    if (pmu && pmu != 15)
        SYSREG_WRITE("pmcr_el0", 1u << 6);
    // User code may read the counter.
    SYSREG_WRITE("cntkctl_el1", 2);
    SYSREG_WRITE("ttbr0_el1", (uintptr_t)empty_root + kernel_region - KERNEL_BASE_ARM64);
    isb();
    gic_start(info, c);
}

bool machine_core_boot(const struct bootinfo *info, unsigned index, uint64_t stack)
{
    if (!has_psci || index >= VX_CORES_MAX)
        return false;
    uint64_t to_physical = kernel_region - KERNEL_BASE_ARM64;
    struct start *s = &starts[index];
    *s = (struct start){.ttbr0 = early_identity() + to_physical,
                        .ttbr1 = kernel_root,
                        .mair = SYSREG_READ("mair_el1"),
                        .tcr = SYSREG_READ("tcr_el1"),
                        .stack = stack,
                        .index = index,
                        .to_physical = to_physical};
    // Read with the MMU off.
    __asm__ volatile("dc civac, %0" : : "r"(s) : "memory");
    __asm__ volatile("dc civac, %0\n\tdsb sy" : : "r"((uint8_t *)s + sizeof *s - 1) : "memory");
    cpus[index].affinity = info->cpu[index];
    started = index + 1;
    if (psci(0xC4000003, info->cpu[index], (uintptr_t)secondary_entry + to_physical,
             (uintptr_t)s + to_physical))
        return false;
    uint64_t end = machine_now() + 5000000000;
    while (!atomic_load(&claim[index])) {
        uint32_t waiting = 0;
        if (machine_now() > end && atomic_compare_exchange_strong(&claim[index], &waiting, 2))
            return false;
    }
    running = index + 1;
    return true;
}

// ---- memory and page tables: the portable core's seam ----

void *machine_phys(uint64_t pa)
{
    return (void *)(DIRECT_BASE + pa);
}

uint64_t machine_pa(const void *p)
{
    return (uintptr_t)p - DIRECT_BASE;
}

uint64_t machine_direct_base(void)
{
    return DIRECT_BASE;
}

// Descriptors: valid, then table-or-page, attribute index, AP, shareability, AF,
// nG, and the two execute-never bits.
#define D_VALID UINT64_C(1)
#define D_TABLE UINT64_C(2) // also: a page at the last level
#define D_ATTR(n) (UINT64_C(n) << 2)
#define D_USER (UINT64_C(1) << 6)
#define D_READ_ONLY (UINT64_C(1) << 7)
#define D_SHARED (UINT64_C(3) << 8)
#define D_AF (UINT64_C(1) << 10)
#define D_NOT_GLOBAL (UINT64_C(1) << 11)
#define D_PXN (UINT64_C(1) << 53)
#define D_UXN (UINT64_C(1) << 54)
#define D_ADDRESS UINT64_C(0x0000FFFFFFFFF000)

// MAIR indices, as early_mmu_registers sets them.
static uint64_t type_bits(enum pt_type type)
{
    return type == PT_NORMAL   ? D_ATTR(0) | D_SHARED
           : type == PT_DEVICE ? D_ATTR(1)
                               : D_ATTR(2) | D_SHARED;
}

unsigned machine_pt_levels(void)
{
    return 3;
}

// The user's tables are their own root: the kernel's half is in TTBR1.
unsigned machine_pt_user_entries(void)
{
    return 512;
}

void machine_pt_root_init(uint64_t root)
{
    (void)root;
}

uint64_t machine_pte_table(uint64_t pa)
{
    return pa | D_VALID | D_TABLE;
}

uint64_t machine_pte_leaf(uint64_t pa, unsigned access, enum pt_type type, bool user)
{
    uint64_t e = pa | D_VALID | D_TABLE | D_AF | type_bits(type) | D_PXN;
    if (user)
        e |= D_USER | D_NOT_GLOBAL;
    if (!user || !(access & PT_EXEC))
        e |= D_UXN;
    if (!(access & PT_WRITE))
        e |= D_READ_ONLY;
    return e;
}

uint64_t machine_kernel_leaf(uint64_t pa, unsigned access, enum pt_type type, bool block)
{
    uint64_t e = pa | D_VALID | D_AF | type_bits(type) | D_UXN;
    if (!block)
        e |= D_TABLE;
    if (!(access & PT_EXEC))
        e |= D_PXN;
    if (!(access & PT_WRITE))
        e |= D_READ_ONLY;
    return e;
}

bool machine_pte_user_reachable(uint64_t pte)
{
    return (pte & D_USER) || !(pte & D_UXN);
}

uint64_t machine_counter_kind(void)
{
    return 1;
}

bool machine_pte_present(uint64_t pte)
{
    return pte & D_VALID;
}

bool machine_pte_is_block(uint64_t pte)
{
    return !(pte & D_TABLE);
}

uint64_t machine_pte_address(uint64_t pte)
{
    return pte & D_ADDRESS;
}

unsigned machine_pte_access(uint64_t pte)
{
    unsigned access = PT_READ;
    if (!(pte & D_READ_ONLY))
        access |= PT_WRITE;
    if (pte & D_USER ? !(pte & D_UXN) : !(pte & D_PXN))
        access |= PT_EXEC;
    return access;
}

enum pt_type machine_pte_type(uint64_t pte)
{
    unsigned n = pte >> 2 & 7;
    return n == 0 ? PT_NORMAL : n == 1 ? PT_DEVICE : PT_UNCACHED;
}

void machine_pt_commit(void)
{
    __asm__ volatile("dsb ishst\n\tisb" : : : "memory");
}

void machine_cache_flush(uint64_t pa)
{
    const uint8_t *p = machine_phys(pa);
    for (size_t i = 0, line = data_line(); i < PAGE_SIZE; i += line)
        __asm__ volatile("dc civac, %0" : : "r"(p + i) : "memory");
    __asm__ volatile("dsb sy" : : : "memory");
}

void machine_code_publish(uint64_t pa)
{
    const uint8_t *p = machine_phys(pa);
    for (size_t i = 0, line = data_line(); i < PAGE_SIZE; i += line)
        __asm__ volatile("dc cvau, %0" : : "r"(p + i) : "memory");
    // The whole instruction cache: it may be indexed by virtual address.
    __asm__ volatile("dsb ish\n\tic ialluis\n\tdsb ish\n\tisb" : : : "memory");
}

// Each core passes an exception entry and return, which serialise it.
void machine_sync_cores(struct space *space)
{
    (void)space;
    machine_flush_all_cores();
}

void kernel_tables_switch(uint64_t root, uint64_t empty, uint64_t to_physical);

void machine_kernel_tables(uint64_t root)
{
    uint64_t to_physical = kernel_region - KERNEL_BASE_ARM64;
    kernel_root = root;
    __asm__ volatile("dsb ishst" : : : "memory");
    kernel_tables_switch(root, (uintptr_t)empty_root + to_physical, to_physical);
}
