// SPDX-License-Identifier: BSD-2-Clause
// amd64: the 16550, SYSCALL and interrupts, the local APIC, page tables, and
// starting cores.
#include <abi/abi.h>
#include <kbase/frame.h>
#include <kbase/line.h>
#include <kbase/ports.h>
#include <kbase/space.h>
#include <kbase/syscall.h>
#include <kbase/trace.h>
#include <kernel/cpu.h>
#include <kernel/machine.h>
#include <rt/inttypes.h>
#include <rt/panic.h>
#include <rt/string.h>

#include "cpu.h"
#include "early.h"

enum {
    MSR_APIC_BASE = 0x1b,
    MSR_EFER = 0xc0000080,
    MSR_STAR = 0xc0000081,
    MSR_LSTAR = 0xc0000082,
    MSR_SFMASK = 0xc0000084,
    MSR_FS_BASE = 0xc0000100,
    MSR_GS_BASE = 0xc0000101,
    MSR_KERNEL_GS_BASE = 0xc0000102,
    IO_CLOSED = 0xffff, // an I/O map base past the TSS denies every port
    VECTOR_LINE = 0x30, // the IOAPIC's input n has vector VECTOR_LINE + n
    VECTOR_TIMER = 0xf0,
    VECTOR_KICK = 0xf1,
    VECTOR_FLUSH = 0xf2,
    VECTOR_SPURIOUS = 0xff,
    IDT_ENTRIES = 256,
    // The local APIC's registers, as 32-bit words.
    APIC_TPR = 0x80 / 4,
    APIC_ID = 0x20 / 4,
    APIC_EOI = 0xb0 / 4,
    APIC_SPURIOUS = 0xf0 / 4,
    APIC_ICR = 0x300 / 4,
    APIC_ICR_HIGH = 0x310 / 4,
    APIC_TIMER = 0x320 / 4,
    APIC_COUNT = 0x380 / 4,
    APIC_CURRENT = 0x390 / 4,
    APIC_DIVIDE = 0x3e0 / 4,
    // The IOAPIC: an index register, a window, and two words an input.
    IOAPIC_WINDOW = 0x10 / 4,
    IOAPIC_VERSION = 1,
    IOAPIC_ENTRIES = 0x10,
    ENTRY_ACTIVE_LOW = 1u << 13,
    ENTRY_REMOTE_IRR = 1u << 14,
    ENTRY_LEVEL = 1u << 15,
    ENTRY_MASKED = 1u << 16,
};

struct [[gnu::packed]] tss {
    uint32_t reserved0;
    uint64_t rsp[3], reserved1, ist[7], reserved2;
    uint16_t reserved3, io_map;
};

struct cpu {
    struct cpu *self;
    struct user_regs *regs; // of the running thread: start.S stores there
    uint64_t stack, scratch;
    unsigned index;
    uint32_t apic;
    struct space *space;        // loaded, or null
    _Atomic uint64_t requested; // flushes asked of this core
    _Atomic uint64_t done;
    uint64_t gdt[7];
    struct tss tss;
    // The TSS's I/O bitmap, right after it, with the byte of ones that ends it.
    uint8_t io[PORTS_BYTES + 1];
    uint64_t io_generation; // of what io holds
    // NMI, debug, double fault and machine check. Each core's own: two can be
    // in them at once.
    alignas(16) uint8_t fatal_stack[4096];
};
static_assert(offsetof(struct cpu, self) == CPU_SELF && offsetof(struct cpu, regs) == CPU_REGS &&
              offsetof(struct cpu, stack) == CPU_STACK &&
              offsetof(struct cpu, scratch) == CPU_SCRATCH);

static struct cpu cpus[VX_CORES_MAX];
static unsigned running = 1;
// Cores asked to start, whether or not they answered in time: one that arrives
// late is halted in the old kernel's text.
static unsigned started = 1;
static uint64_t kernel_region, kernel_root, counter_hz, apic_hz;
static volatile uint32_t *apic;

static void wrmsr(uint32_t msr, uint64_t value)
{
    __asm__ volatile("wrmsr"
                     :
                     : "a"((uint32_t)value), "d"((uint32_t)(value >> 32)), "c"(msr)
                     : "memory");
}

static uint64_t rdmsr(uint32_t msr)
{
    uint32_t low, high;
    __asm__ volatile("rdmsr" : "=a"(low), "=d"(high) : "c"(msr));
    return (uint64_t)high << 32 | low;
}

static void cpuid(uint32_t leaf, uint32_t r[4])
{
    __asm__ volatile("cpuid" : "=a"(r[0]), "=b"(r[1]), "=c"(r[2]), "=d"(r[3]) : "a"(leaf), "c"(0));
}

static struct cpu *here(void)
{
    struct cpu *c;
    __asm__ volatile("mov %%gs:0, %0" : "=r"(c));
    return c;
}

void machine_cpu_init(unsigned index)
{
    struct cpu *c = &cpus[index];
    c->self = c;
    c->index = index;
    wrmsr(MSR_GS_BASE, (uintptr_t)c);
    wrmsr(MSR_KERNEL_GS_BASE, 0); // the user's
}

unsigned machine_core(void)
{
    return here()->index;
}

static enum console_kind console;
static uint64_t console_base;
static uint32_t console_stride = 1;
static uint16_t pm1a_control;
static uint32_t s5_type;

static void out8(uint16_t port, uint8_t value)
{
    __asm__ volatile("outb %0, %1" : : "a"(value), "Nd"(port));
}

static uint8_t in8(uint16_t port)
{
    uint8_t value;
    __asm__ volatile("inb %1, %0" : "=a"(value) : "Nd"(port));
    return value;
}

void machine_console_init(const struct bootinfo *info)
{
    console = info->console.kind;
    console_base = info->console.base;
    console_stride = info->console.stride ? info->console.stride : 1;
    pm1a_control = (uint16_t)info->pm1a_control;
    s5_type = info->s5_type;
    kernel_region = info->kernel_region;
    counter_hz = info->counter_hz;
}

static uint8_t uart_read(unsigned n)
{
    if (console == CONSOLE_16550_PIO)
        return in8((uint16_t)(console_base + n * console_stride));
    return *(const volatile uint8_t *)machine_phys(console_base + n * console_stride);
}

static void uart_write(uint8_t value)
{
    if (console == CONSOLE_16550_PIO)
        out8((uint16_t)console_base, value);
    else
        *(volatile uint8_t *)(DIRECT_BASE + console_base) = value;
}

void machine_console_write(const char *text, size_t n)
{
    enum { LINE_STATUS = 5, EMPTY = 0x20 };
    if (console != CONSOLE_16550_PIO && console != CONSOLE_16550_MMIO)
        return;
    for (size_t i = 0; i < n; i++) {
        while (!(uart_read(LINE_STATUS) & EMPTY)) {
        }
        uart_write((uint8_t)text[i]);
    }
}

bool machine_can_off(void)
{
    return pm1a_control;
}

void machine_off(void)
{
    if (pm1a_control) // ACPI S5: sleep type, then sleep enable
        __asm__ volatile("outw %0, %1"
                         :
                         : "a"((uint16_t)(s5_type << 10 | 1u << 13)), "Nd"(pm1a_control));
    for (;;)
        __asm__ volatile("cli\n\thlt");
}

// ---- traps ----

struct gate {
    uint16_t offset_low, selector;
    uint8_t stack, type;
    uint16_t offset_middle;
    uint32_t offset_high, reserved;
};

struct [[gnu::packed]] descriptor {
    uint16_t limit;
    uint64_t base;
};

#define GDT_CODE UINT64_C(0x00af9a000000ffff)
#define GDT_DATA UINT64_C(0x00cf92000000ffff)
#define GDT_USER_DATA UINT64_C(0x00cff2000000ffff)
#define GDT_USER_CODE UINT64_C(0x00affa000000ffff)

static const uint64_t early_gdt[] = {0, GDT_CODE, GDT_DATA};
static struct gate idt[IDT_ENTRIES];

extern const char interrupt_stubs[];
void load_tables(const struct descriptor *gdt_at, const struct descriptor *idt_at);
void syscall_entry(void);
void machine_return(const struct user_regs *regs, uint64_t stack);
void fp_save(void *area);
void fp_load(const void *area);
[[noreturn]] void trap_syscall(void);
[[noreturn]] void trap_user(uint64_t vector, uint64_t error, uint64_t address);
void trap_kernel(uint64_t vector, uint64_t error, uint64_t address, uint64_t fault);

static void set_gates(void)
{
    for (unsigned i = 0; i < IDT_ENTRIES; i++) {
        uint64_t at = (uintptr_t)interrupt_stubs + 16u * i;
        // NMI, double fault and machine check come on their own stack.
        idt[i] = (struct gate){.offset_low = (uint16_t)at,
                               .selector = SEL_KERNEL_CODE,
                               .stack = i == 1 || i == 2 || i == 8 || i == 18,
                               .type = 0x8e,
                               .offset_middle = (uint16_t)(at >> 16),
                               .offset_high = (uint32_t)(at >> 32)};
    }
}

static void load(const uint64_t *gdt, size_t size)
{
    const struct descriptor gdt_at = {(uint16_t)(size - 1), (uintptr_t)gdt};
    const struct descriptor idt_at = {sizeof idt - 1, (uintptr_t)idt};
    load_tables(&gdt_at, &idt_at);
}

void early_traps(void)
{
    // No-execute entries are honoured, and supervisor code obeys read-only ones.
    wrmsr(MSR_EFER, rdmsr(MSR_EFER) | 1u << 11);
    uint64_t cr0;
    __asm__ volatile("mov %%cr0, %0" : "=r"(cr0));
    __asm__ volatile("mov %0, %%cr0" : : "r"(cr0 | 1u << 16));
    set_gates();
    load(early_gdt, sizeof early_gdt);
}

static _Atomic bool stopping;

// Each core has its own fault stack: nothing to give up.
void machine_halt_in_panic(void)
{
    machine_halt();
}

void machine_halt(void)
{
    for (;;)
        __asm__ volatile("cli\n\thlt");
}

static _Atomic unsigned parked; // cores halted for a stop
// A warm boot: the boot core waits for the jump instead of halting.
static _Atomic bool warming;
static const struct warm_jump *_Atomic go;
static _Atomic bool down[VX_CORES_MAX]; // counted as parked

[[noreturn]] static void jump(const struct warm_jump *j);

void machine_park_if_stopped(void)
{
    if (!atomic_load(&stopping))
        return;
    // An NMI can find a core already here (stop_nmi), and can find one with the
    // user's GS (around each swapgs): which core this is comes from its APIC.
    unsigned core = 0;
    uint32_t id = apic[APIC_ID] >> 24;
    while (core + 1 < running && cpus[core].apic != id)
        core++;
    wrmsr(MSR_GS_BASE, (uintptr_t)&cpus[core]); // it does not go back to user
    if (atomic_exchange(&down[core], true))
        return;
    atomic_fetch_add(&parked, 1);
    if (atomic_load(&warming) && !core) {
        uint64_t until = machine_now() + 2'000'000'000;
        const struct warm_jump *j;
        while (!(j = atomic_load(&go))) {
            if (machine_now() > until)
                machine_reset();
        }
        jump(j);
    }
    machine_halt();
}

// The NMI of a stop. A core that stopped by itself first, from a spin, is
// halted already when it comes, and goes back to where it was.
static bool stop_nmi(void)
{
    machine_park_if_stopped(); // returns if not stopping, or down already
    return atomic_load(&stopping);
}

void machine_reset_keeps_memory(void) {} // no such reset

void machine_reset(void)
{
    out8(0xcf9, 0x06);
    machine_halt();
}

void machine_clean(const void *p, size_t n)
{
    for (uintptr_t at = (uintptr_t)p & ~(uintptr_t)63; at < (uintptr_t)p + n; at += 64)
        __asm__ volatile("clflush (%0)" : : "r"(at) : "memory");
    __asm__ volatile("mfence" : : : "memory");
}

// No watchdog on this arch (platform §4.2).
bool machine_watchdog_present(void)
{
    return false;
}

void machine_watchdog_refresh(void) {}

// ---- time ----

static uint64_t counter(void)
{
    uint32_t low, high;
    __asm__ volatile("lfence\n\trdtsc" : "=a"(low), "=d"(high));
    return (uint64_t)high << 32 | low;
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

static void wait_ns(uint64_t ns)
{
    for (uint64_t end = machine_now() + ns; machine_now() < end;)
        __asm__ volatile("pause");
}

void machine_timer_set(uint64_t ns)
{
    if (ns == UINT64_MAX) {
        apic[APIC_COUNT] = 0;
        return;
    }
    uint64_t now = machine_now(), delta = ns > now ? ns - now : 0;
    if (delta > UINT64_C(1000000000))
        delta = UINT64_C(1000000000);
    uint64_t count = delta * apic_hz / UINT64_C(1000000000) + 1;
    apic[APIC_COUNT] = count > UINT32_MAX ? UINT32_MAX : (uint32_t)count;
}

// ---- the local APIC ----

bool machine_map_devices(const struct bootinfo *info, bool (*map)(uint64_t pa, uint64_t size))
{
    // The start page too, to write a starting core's code there.
    return map(info->lapic, PAGE_SIZE) && (!info->ioapic || map(info->ioapic, PAGE_SIZE)) &&
           (!info->start_page || map(info->start_page, 2 * PAGE_SIZE));
}

static void apic_send(uint32_t id, uint32_t command)
{
    apic[APIC_ICR_HIGH] = id << 24;
    apic[APIC_ICR] = command;
    while (apic[APIC_ICR] & 1u << 12) {
    }
}

static volatile uint32_t *ioapic;
static uint32_t ioapic_base, ioapic_inputs; // the first GSI and how many

static uint32_t ioapic_read(uint32_t at)
{
    ioapic[0] = at;
    return ioapic[IOAPIC_WINDOW];
}

static void ioapic_write(uint32_t at, uint32_t value)
{
    ioapic[0] = at;
    ioapic[IOAPIC_WINDOW] = value;
}

static uint32_t entry_of(uint32_t number)
{
    return IOAPIC_ENTRIES + 2 * (number - ioapic_base);
}

bool machine_line_valid(uint32_t number)
{
    return number >= ioapic_base && number - ioapic_base < ioapic_inputs;
}

bool machine_dma_coherent(void)
{
    return true;
}

// ---- message interrupts ----
// The vectors past the IOAPIC's. Nothing remaps them: any device can raise any
// (decision 28).

static uint32_t msi_base(void)
{
    return VECTOR_LINE + ioapic_inputs;
}

uint32_t machine_msi_slots(void)
{
    uint32_t n = VECTOR_TIMER - msi_base();
    return n < MSI_SLOTS ? n : MSI_SLOTS;
}

uint32_t machine_msi_move(uint32_t slot, unsigned core, struct vx_vector *out)
{
    if (cpus[core].apic > 0xff)
        return VX_UNSUPPORTED;
    *out = (struct vx_vector){
        .address = 0xfee00000u | cpus[core].apic << 12, .data = msi_base() + slot, .core = core};
    return VX_OK;
}

uint32_t machine_msi_open(uint32_t, uint32_t slot, unsigned core, struct vx_vector *out)
{
    return machine_msi_move(slot, core, out);
}

// One already sent raises a vector that is nobody's, or the next holder's: an
// arrival is only ever a hint to read the device.
void machine_msi_close(uint32_t) {}

int machine_msi_test(void)
{
    return -1;
}

// No IOMMU is driven here yet: streams are unconfined, and say so.
bool machine_iommu(const struct bootinfo *, uint64_t)
{
    return true;
}

void machine_dma_barrier(void)
{
    __asm__ volatile("mfence" ::: "memory");
}

bool machine_has_ports(void)
{
    return true;
}

static bool overlaps(uint32_t base, uint32_t count, uint32_t at, uint32_t n)
{
    return n && base < at + n && at < base + count;
}

bool machine_ports_kernel(uint32_t base, uint32_t count)
{
    return (console == CONSOLE_16550_PIO &&
            overlaps(base, count, (uint32_t)console_base, 8 * console_stride)) ||
           overlaps(base, count, pm1a_control, pm1a_control ? 2 : 0) ||
           overlaps(base, count, 0xcf8, 8) ||                                // PCI, and reset
           overlaps(base, count, 0x20, 2) || overlaps(base, count, 0xa0, 2); // the 8259s
}

uint32_t machine_line_open(uint32_t number, uint32_t flags, unsigned core)
{
    uint32_t low = (VECTOR_LINE + number - ioapic_base) | ENTRY_MASKED |
                   (flags & VX_LINE_LEVEL ? ENTRY_LEVEL : 0) |
                   (flags & VX_LINE_ACTIVE_LOW ? ENTRY_ACTIVE_LOW : 0);
    ioapic_write(entry_of(number), low);
    ioapic_write(entry_of(number) + 1, cpus[core].apic << 24);
    return VX_OK;
}

void machine_line_mask(uint32_t number, bool masked)
{
    if (!machine_line_valid(number))
        return;
    uint32_t low = ioapic_read(entry_of(number));
    ioapic_write(entry_of(number), masked ? low | ENTRY_MASKED : low & ~(uint32_t)ENTRY_MASKED);
}

void machine_line_close(uint32_t number)
{
    ioapic_write(entry_of(number), ENTRY_MASKED);
}

uint32_t machine_line_steer(uint32_t number, unsigned core)
{
    uint32_t low = ioapic_read(entry_of(number));
    if (low & ENTRY_LEVEL && low & ENTRY_REMOTE_IRR)
        return VX_BUSY;
    // One word, and no masking: a masked input drops an edge.
    ioapic_write(entry_of(number) + 1, cpus[core].apic << 24);
    return VX_OK;
}

// What firmware left unmasked is nobody's.
static void ioapic_start(const struct bootinfo *info)
{
    if (!info->ioapic)
        return;
    ioapic = (volatile uint32_t *)(DIRECT_BASE + info->ioapic);
    ioapic_base = info->ioapic_gsi_base;
    uint32_t inputs = (ioapic_read(IOAPIC_VERSION) >> 16 & 0xff) + 1;
    ioapic_inputs = inputs < VECTOR_TIMER - VECTOR_LINE ? inputs : VECTOR_TIMER - VECTOR_LINE;
    for (uint32_t i = 0; i < ioapic_inputs; i++)
        machine_line_close(ioapic_base + i);
}

static void send(unsigned core, unsigned vector)
{
    apic_send(cpus[core].apic, 1u << 14 | vector);
}

void machine_stop_others(void)
{
    atomic_store(&stopping, true);
    for (unsigned i = 0; i < running; i++) {
        if (i != machine_core())
            apic_send(cpus[i].apic, 1u << 14 | 4u << 8); // NMI
    }
    // Waited for, so that no driver writes its device after the quiesce list;
    // bounded, for a core that cannot answer.
    uint64_t until = machine_now() + 10'000'000;
    for (uint32_t turn = 0;
         turn < 1u << 26 && atomic_load(&parked) + 1 < running && machine_now() < until; turn++) {
    }
}

// ---- warm boot ----

// The copying code has this as a number.
static_assert(KERNEL_REGION_PANIC == 0x7f0000);
extern const char warm_code_start[], warm_code_end[];
[[noreturn]] void machine_warm_enter(uint64_t from, uint64_t length, uint64_t region,
                                     uint64_t entry, uint64_t info, uint64_t code, uint64_t root);

// Maps [at, at + size) at its own address in 2 MiB pages, taking tables from
// j's frames. False if they run out.
static bool identity(struct warm_jump *j, uint64_t at, uint64_t size)
{
    for (uint64_t a = at & ~UINT64_C(0x1fffff); a < at + size; a += 0x200000) {
        uint64_t *table = machine_phys(j->root);
        for (unsigned shift = 39; shift > 21; shift -= 9) {
            uint64_t *e = &table[a >> shift & 511];
            if (!*e) {
                uint64_t frame = j->n_frames < 16 ? frame_alloc(0) : 0;
                if (!frame)
                    return false;
                j->frames[j->n_frames++] = frame;
                *e = frame | 3; // present, writable
            }
            table = machine_phys(*e & ~UINT64_C(0xfff));
        }
        table[a >> 21 & 511] = a | 0x83; // present, writable, large
    }
    return true;
}

void machine_warm_release(struct warm_jump *j)
{
    for (uint32_t i = 0; i < j->n_frames; i++)
        frame_free(j->frames[i], 0);
    j->n_frames = 0;
}

bool machine_warm_prepare(struct warm_jump *j, const struct bootinfo *)
{
    j->n_frames = 0;
    uint64_t code = frame_alloc(0), root = frame_alloc(0);
    if (code)
        j->frames[j->n_frames++] = code;
    if (root)
        j->frames[j->n_frames++] = root;
    j->code = code;
    j->root = root;
    bool ok = code && root;
    if (ok) {
        // The kernel's half, so that loading this root changes nothing under
        // the code that does it.
        const uint64_t *from = machine_phys(kernel_root);
        uint64_t *to = machine_phys(root);
        for (unsigned i = 256; i < 512; i++)
            to[i] = from[i];
        memcpy(machine_phys(code), warm_code_start, (size_t)(warm_code_end - warm_code_start));
        ok = identity(j, code, PAGE_SIZE) && identity(j, j->region, KERNEL_REGION_SIZE) &&
             identity(j, j->from, j->length);
    }
    if (!ok)
        machine_warm_release(j);
    return ok;
}

const struct boot_kept *machine_iommu_kept(uint32_t *n)
{
    static const struct boot_kept none;
    *n = 0;
    return &none;
}

bool machine_iommu_stop(void)
{
    return true; // none is driven here
}

void machine_warm_stop(void)
{
    atomic_store(&warming, true);
    machine_stop_others();
}

// On the boot core, interrupts off.
static void jump(const struct warm_jump *j)
{
    // The other cores halt in code about to be overwritten, where an SMI would
    // resume them: INIT leaves them waiting for the next kernel's start-up.
    for (unsigned i = 1; i < started; i++)
        apic_send(cpus[i].apic, 0x4500);
    wait_ns(10000000);
    apic[APIC_TIMER] = 1u << 16;
    apic[APIC_COUNT] = 0;
    for (uint32_t i = 0; i < ioapic_inputs; i++)
        machine_line_close(ioapic_base + i);
    // A warm boot is taken in a trap, maybe over an interrupt's handler: what
    // is left in service would keep the next kernel's timer from arriving.
    for (unsigned turn = 0; turn < 256; turn++)
        apic[APIC_EOI] = 0;
    machine_warm_enter(j->from, j->length, j->region, j->entry, j->info, j->code, j->root);
}

void machine_warm_jump(const struct warm_jump *j)
{
    if (!machine_core())
        jump(j);
    atomic_store(&go, j);
    machine_halt(); // the boot core sends this one INIT
}

void machine_kick(unsigned core)
{
    if (core < running && core != machine_core())
        send(core, VECTOR_KICK);
}

static void apic_start(const struct bootinfo *info, struct cpu *c)
{
    apic = (volatile uint32_t *)(DIRECT_BASE + info->lapic);
    // Firmware may leave x2APIC on, where the registers below do not exist. It
    // is left only through disabled (F-kernel-26).
    uint64_t base = rdmsr(MSR_APIC_BASE);
    if (base & 1u << 10) {
        base &= ~(uint64_t)(1u << 10 | 1u << 11);
        wrmsr(MSR_APIC_BASE, base);
    }
    wrmsr(MSR_APIC_BASE, base | 1u << 11);
    apic[APIC_TPR] = 0;
    apic[APIC_SPURIOUS] = 1u << 8 | VECTOR_SPURIOUS;
    apic[APIC_DIVIDE] = 3; // by 16
    if (!c->index) {
        // The 8259s are not used: their vectors moved clear, then masked.
        out8(0x20, 0x11), out8(0xa0, 0x11);
        out8(0x21, 0x20), out8(0xa1, 0x28);
        out8(0x21, 4), out8(0xa1, 2);
        out8(0x21, 1), out8(0xa1, 1);
        out8(0x21, 0xff), out8(0xa1, 0xff);
        apic[APIC_TIMER] = 1u << 16;
        apic[APIC_COUNT] = UINT32_MAX;
        wait_ns(10000000);
        apic_hz = (uint64_t)(UINT32_MAX - apic[APIC_CURRENT]) * 100;
        apic[APIC_COUNT] = 0;
        ioapic_start(info);
    }
    apic[APIC_TIMER] = VECTOR_TIMER; // one shot
}

// ---- translations ----

static uint64_t region_address(const void *p)
{
    return (uintptr_t)p - KERNEL_BASE_AMD64 + kernel_region;
}

static void load_root(uint64_t root)
{
    __asm__ volatile("mov %0, %%cr3" : : "r"(root) : "memory");
}

static void join(struct space *s, unsigned core)
{
    atomic_fetch_or(&s->cores[core / 64], UINT64_C(1) << (core % 64));
}

static void leave(struct space *s, unsigned core)
{
    atomic_fetch_and(&s->cores[core / 64], ~(UINT64_C(1) << (core % 64)));
}

// Joins before loading the root and leaves after loading another (M01-3 §4.5).
void machine_space_switch(struct space *space)
{
    struct cpu *c = here();
    struct space *old = c->space;
    if (space == old)
        return;
    if (space)
        join(space, c->index);
    load_root(space ? space->pt.root : kernel_root);
    if (old)
        leave(old, c->index);
    c->space = space;
}

// Answers the flushes asked of this core: it leaves the space it has loaded.
static void serve(struct cpu *c)
{
    uint64_t r = atomic_load(&c->requested);
    if (r == atomic_load(&c->done))
        return;
    load_root(kernel_root);
    if (c->space)
        leave(c->space, c->index);
    c->space = nullptr;
    atomic_store(&c->done, r);
}

// The cores named, this one not among them, have flushed when it returns.
static void shoot(const uint64_t cores[4])
{
    struct cpu *self = here();
    uint32_t want[VX_CORES_MAX]; // the low half is enough to compare
    for (unsigned i = 0; i < running; i++) {
        if (!(cores[i / 64] >> (i % 64) & 1))
            continue;
        want[i] = (uint32_t)atomic_fetch_add(&cpus[i].requested, 1) + 1;
        send(i, VECTOR_FLUSH);
    }
    for (unsigned i = 0; i < running; i++) {
        if (!(cores[i / 64] >> (i % 64) & 1))
            continue;
        while ((int32_t)((uint32_t)atomic_load(&cpus[i].done) - want[i]) < 0) {
            serve(self);
            __asm__ volatile("pause");
        }
    }
}

static void others(struct space *space, uint64_t cores[4])
{
    atomic_thread_fence(memory_order_seq_cst);
    unsigned self = machine_core();
    for (unsigned i = 0; i < 4; i++)
        cores[i] = atomic_load(&space->cores[i]);
    cores[self / 64] &= ~(UINT64_C(1) << (self % 64));
}

void machine_tlb_flush(struct space *space, uint64_t va, uint64_t pages)
{
    uint64_t cores[4];
    if (here()->space == space) {
        if (pages > 32) {
            load_root(space->pt.root);
        } else {
            for (uint64_t i = 0; i < pages; i++)
                __asm__ volatile("invlpg (%0)" : : "r"(va + i * PAGE_SIZE) : "memory");
        }
    }
    others(space, cores);
    shoot(cores);
}

// A core returning to user code serialises.
void machine_sync_cores(struct space *space)
{
    uint64_t cores[4];
    others(space, cores);
    shoot(cores);
}

void machine_space_retire(struct space *space)
{
    uint64_t cores[4];
    if (here()->space == space)
        machine_space_switch(nullptr);
    others(space, cores);
    shoot(cores);
}

void machine_flush_all_cores(void)
{
    uint64_t cores[4] = {0};
    unsigned self = machine_core();
    for (unsigned i = 0; i < running; i++) {
        if (i != self)
            cores[i / 64] |= UINT64_C(1) << (i % 64);
    }
    struct cpu *c = here();
    struct space *s = c->space;
    machine_space_switch(nullptr);
    machine_space_switch(s);
    shoot(cores);
}

void machine_spin(void)
{
    machine_park_if_stopped();
    serve(here());
    __asm__ volatile("pause");
}

// No PCIDs: every switch flushes.
uint32_t machine_asids(void)
{
    return 2;
}

void machine_cache_flush(uint64_t pa)
{
    (void)pa;
}

void machine_code_publish(uint64_t pa)
{
    (void)pa;
}

void machine_kernel_tables(uint64_t root)
{
    kernel_root = root;
    load_root(root);
}

// ---- entry and exit ----

bool machine_random(uint64_t *out)
{
    uint32_t r[4];
    cpuid(7, r);
    bool seed = r[1] >> 18 & 1;
    cpuid(1, r);
    if (!seed && !(r[2] >> 30 & 1))
        return false;
    for (int i = 0; i < 32; i++) {
        uint8_t ok;
        if (seed)
            __asm__ volatile("rdseed %0\n\tsetc %1" : "=r"(*out), "=qm"(ok) : : "cc");
        else
            __asm__ volatile("rdrand %0\n\tsetc %1" : "=r"(*out), "=qm"(ok) : : "cc");
        if (ok)
            return true;
    }
    return false;
}

void machine_fp_init(void *area)
{
    memset(area, 0, FP_BYTES);
    // The x87 control word and MXCSR as after reset. The zero header makes the
    // rest their initial state.
    memcpy(area, &(uint16_t){0x037f}, 2);
    memcpy((uint8_t *)area + 24, &(uint32_t){0x1f80}, 4);
}

void machine_fp_save(void *area)
{
    fp_save(area);
}

void machine_fp_load(const void *area)
{
    fp_load(area);
}

static uint64_t canonical_or_zero(uint64_t a)
{
    return (uint64_t)((int64_t)(a << 16) >> 16) == a ? a : 0;
}

void machine_tls_load(uint64_t value)
{
    wrmsr(MSR_FS_BASE, canonical_or_zero(value));
}

// r[] is rax, rbx, rcx, rdx, rsi, rdi, rbp, r8-r15, rsp, rip, rflags.
enum { R_AX, R_DX = 3, R_SI, R_DI, R_R8 = 7, R_R9, R_R10, R_SP = 15, R_IP, R_FLAGS };
static const unsigned argument[6] = {R_DI, R_SI, R_DX, R_R10, R_R8, R_R9};

uint64_t machine_reg_number(const struct user_regs *regs)
{
    return regs->r[R_AX];
}

uint64_t machine_reg_arg(const struct user_regs *regs, unsigned i)
{
    return regs->r[argument[i]];
}

void machine_reg_set_arg(struct user_regs *regs, unsigned i, uint64_t value)
{
    regs->r[argument[i]] = value;
}

void machine_reg_result(struct user_regs *regs, uint32_t status, const uint64_t result[4])
{
    regs->r[R_AX] = status;
    regs->r[R_DI] = result[0];
    regs->r[R_SI] = result[1];
    regs->r[R_DX] = result[2];
    regs->r[R_R8] = result[3];
}

void machine_reg_rewind(struct user_regs *regs)
{
    regs->r[R_IP] -= 2; // the length of SYSCALL
}

void machine_reg_init(struct user_regs *regs, uint64_t entry, uint64_t sp, uint64_t arg)
{
    memset(regs, 0, sizeof *regs);
    regs->r[R_DI] = arg;
    regs->r[R_IP] = entry;
    regs->r[R_SP] = sp;
}

void machine_reg_set_pc(struct user_regs *regs, uint64_t pc)
{
    regs->r[R_IP] = pc;
}

uint64_t machine_reg_pc(const struct user_regs *regs)
{
    return regs->r[R_IP];
}

uint64_t machine_reg_sp(const struct user_regs *regs)
{
    return regs->r[R_SP];
}

// The arithmetic flags, DF, AC and ID are the program's (M01-4 §4.1).
#define FLAGS_USER UINT64_C(0x240cd5)

// struct vx_regs_amd64 is rax, rbx, rcx, rdx, rsi, rdi, rbp, rsp, r8-r15, rip,
// rflags, fs_base, gs_base. The kernel keeps no gs for a program: 0, ignored.
size_t machine_regs_size(void)
{
    return sizeof(struct vx_regs_amd64);
}

void machine_regs_get(const struct user_regs *regs, uint64_t tls, void *out)
{
    struct vx_regs_amd64 *r = out;
    memcpy(r, regs->r, 7 * sizeof regs->r[0]); // rax to rbp
    r->rsp = regs->r[R_SP];
    memcpy(r->r8_to_r15, &regs->r[R_R8], sizeof r->r8_to_r15);
    r->rip = regs->r[R_IP];
    r->rflags = (regs->r[R_FLAGS] & FLAGS_USER) | 0x202;
    r->fs_base = tls;
    r->gs_base = 0;
}

static uint64_t user_or_zero(uint64_t a)
{
    return a <= VX_USER_HIGH ? a : 0;
}

void machine_regs_set(struct user_regs *regs, uint64_t *tls, const void *in)
{
    const struct vx_regs_amd64 *r = in;
    memcpy(regs->r, r, 7 * sizeof regs->r[0]);
    regs->r[R_SP] = user_or_zero(r->rsp);
    memcpy(&regs->r[R_R8], r->r8_to_r15, sizeof r->r8_to_r15);
    regs->r[R_IP] = user_or_zero(r->rip);
    regs->r[R_FLAGS] = (r->rflags & FLAGS_USER) | 0x202;
    *tls = user_or_zero(r->fs_base);
}

// The domain's ports, if it has any. A change flushes every core, so that it
// comes back through here.
static void load_ports(struct cpu *c, const struct ioports *io)
{
    if (!io) {
        c->tss.io_map = IO_CLOSED;
        return;
    }
    uint64_t generation = atomic_load_explicit(&io->generation, memory_order_acquire);
    if (generation != c->io_generation) {
        memcpy(c->io, machine_phys(io->page[0]), PAGE_SIZE);
        memcpy(c->io + PAGE_SIZE, machine_phys(io->page[1]), PAGE_SIZE);
        c->io_generation = generation;
    }
    c->tss.io_map = sizeof(struct tss);
}

void machine_enter(struct thread *t)
{
    struct cpu *c = here();
    // A flush asked while we chose: it unloaded the root.
    serve(c);
    if (c->space != &t->domain->space)
        machine_space_switch(&t->domain->space);
    t->regs.r[R_FLAGS] = (t->regs.r[R_FLAGS] & FLAGS_USER) | 0x202;
    t->regs.r[R_IP] = canonical_or_zero(t->regs.r[R_IP]);
    load_ports(c, t->domain->space.io);
    c->regs = &t->regs;
    machine_return(&t->regs, c->stack);
    __builtin_unreachable();
}

static void interrupt(uint64_t vector)
{
    if (vector == VECTOR_SPURIOUS)
        return;
    trace_event(TRACE_IRQ, 0, vector, 0);
    if (vector == VECTOR_TIMER)
        sched_timer();
    else if (vector == VECTOR_FLUSH)
        serve(here());
    else if (vector >= msi_base() && vector < msi_base() + machine_msi_slots())
        line_message_arrived((uint32_t)vector - msi_base());
    else if (vector >= VECTOR_LINE && vector < msi_base())
        line_arrived(ioapic_base + (uint32_t)vector - VECTOR_LINE);
    apic[APIC_EOI] = 0;
}

void trap_syscall(void)
{
    kernel_entered();
    syscall();
    kernel_run();
}

void trap_user(uint64_t vector, uint64_t error, uint64_t address)
{
    kernel_entered();
    struct user_regs *regs = here()->regs;
    uint64_t pc = regs->r[R_IP];
    if (vector >= 32) {
        interrupt(vector);
    } else if (vector == 2 || vector == 8 || vector == 18) {
        // A core in user mode has not stopped yet: this halts it.
        if (vector == 2)
            machine_park_if_stopped();
        panic("exception %" VX_PRIu64 " from user mode", vector);
    } else if (vector == 14) {
        unsigned access = error & 1u << 4   ? VX_MAP_EXEC
                          : error & 1u << 1 ? VX_MAP_WRITE
                                            : VX_MAP_READ;
        sched_current()->syndrome[0] = error;
        sched_current()->syndrome[1] = vector;
        thread_fault(address, error & 1u << 3 ? 0 : access, pc);
    } else {
        sched_current()->syndrome[0] = error;
        sched_current()->syndrome[1] = vector;
        thread_fault(pc, 0, pc);
    }
    kernel_run();
}

void trap_kernel(uint64_t vector, uint64_t error, uint64_t address, uint64_t fault)
{
    if (vector >= 32) {
        interrupt(vector);
        return;
    }
    if (vector == 2 && stop_nmi())
        return;
    panic("exception %" VX_PRIu64 ", error %" VX_PRIx64 " at %" VX_PRIx64 ", address %" VX_PRIx64,
          vector, error, address, fault);
}

void machine_idle(void)
{
    __asm__ volatile("sti\n\thlt\n\tcli" : : : "memory");
}

// ---- cores ----

void machine_core_start(const struct bootinfo *info, unsigned index, uint64_t stack)
{
    struct cpu *c = &cpus[index];
    uint64_t tss = (uintptr_t)&c->tss;
    c->stack = stack;
    c->apic = (uint32_t)info->cpu[index];
    c->tss = (struct tss){.rsp = {stack},
                          .ist = {(uintptr_t)c->fatal_stack + sizeof c->fatal_stack},
                          .io_map = IO_CLOSED};
    c->io[PORTS_BYTES] = 0xff;
    c->gdt[1] = GDT_CODE;
    c->gdt[2] = GDT_DATA;
    c->gdt[3] = GDT_USER_DATA;
    c->gdt[4] = GDT_USER_CODE;
    c->gdt[5] = (sizeof(struct tss) + sizeof c->io - 1) | (tss & 0xffffff) << 16 |
                UINT64_C(0x89) << 40 | (tss >> 24 & 0xff) << 56;
    c->gdt[6] = tss >> 32;
    load(c->gdt, sizeof c->gdt);
    machine_cpu_init(index); // loading GS cleared its base
    __asm__ volatile("ltr %w0" : : "r"((uint16_t)SEL_TSS));

    uint32_t r[4];
    cpuid(7, r);
    uint64_t cr0, cr4;
    __asm__ volatile("mov %%cr0, %0" : "=r"(cr0));
    __asm__ volatile("mov %%cr4, %0" : "=r"(cr4));
    cr0 = (cr0 & ~UINT64_C(0xc)) | 0x22 | 1u << 16; // FP on: MP, NE; no EM, TS
    cr4 |= 1u << 9 | 1u << 10 | 1u << 18;           // FXSAVE, SIMD exceptions, XSAVE
    if (r[1] >> 7 & 1)
        cr4 |= 1u << 20; // SMEP
    // Not in the baseline: on where the processor has them.
    if (r[1] >> 20 & 1)
        cr4 |= 1u << 21; // SMAP
    if (r[2] >> 2 & 1)
        cr4 |= 1u << 11; // UMIP
    __asm__ volatile("mov %0, %%cr0" : : "r"(cr0));
    __asm__ volatile("mov %0, %%cr4" : : "r"(cr4));
    // XCR0: x87, SSE and AVX state (kernel §6.2). The boot stage required them.
    __asm__ volatile("xsetbv" : : "a"(7), "d"(0), "c"(0));

    wrmsr(MSR_EFER, rdmsr(MSR_EFER) | 1 | 1u << 11);
    wrmsr(MSR_STAR, (uint64_t)SEL_KERNEL_CODE << 32);
    wrmsr(MSR_LSTAR, (uintptr_t)syscall_entry);
    wrmsr(MSR_SFMASK, 0x44700); // IF, TF, DF, AC, NT
    apic_start(info, c);
}

extern const char trampoline_start[], trampoline_end[], secondary_entry[];
void secondary_start(uint64_t index);

static _Atomic uint32_t claim[VX_CORES_MAX]; // 0 waiting, 1 came, 2 given up
// The counter check: the boot core raises `asked`, the new core answers.
static _Atomic uint32_t asked, answered;
static _Atomic uint64_t answer;
enum { ROUNDS = 16 };

void secondary_start(uint64_t index)
{
    uint32_t waiting = 0;
    if (!atomic_compare_exchange_strong(&claim[index], &waiting, 1)) {
        for (;;)
            __asm__ volatile("cli\n\thlt");
    }
    for (uint32_t i = 1; i <= ROUNDS; i++) {
        while (atomic_load(&asked) != i) {
        }
        atomic_store(&answer, counter());
        atomic_store(&answered, i);
    }
    machine_cpu_init((unsigned)index);
    kernel_secondary((unsigned)index);
}

// Whether the new core's counter agrees with this one's in some round.
static bool counters_agree(void)
{
    uint64_t slack = counter_hz / 100000; // 10 µs
    bool agree = false;
    for (uint32_t i = 1; i <= ROUNDS; i++) {
        uint64_t before = counter();
        atomic_store(&asked, i);
        while (atomic_load(&answered) != i) {
        }
        uint64_t after = counter(), theirs = atomic_load(&answer);
        agree = agree || (theirs + slack >= before && theirs <= after + slack);
    }
    return agree;
}

bool machine_core_boot(const struct bootinfo *info, unsigned index, uint64_t stack)
{
    uint64_t page = info->start_page, root = region_address((void *)early_root());
    if (!page || index >= VX_CORES_MAX || info->cpu[index] > 0xfe)
        return false;
    // Loaded from 32-bit code, so below 4 GiB, which the image may not be: a
    // copy of the root in the second start page.
    memcpy(machine_phys(page + PAGE_SIZE), machine_phys(root), PAGE_SIZE);
    root = page + PAGE_SIZE;
    uint8_t *at = machine_phys(page);
    memcpy(at, trampoline_start, (size_t)(trampoline_end - trampoline_start));
    uint64_t parameters[] = {root, kernel_root, stack, index, (uintptr_t)secondary_entry};
    memcpy(at + TRAMPOLINE_PARAMS, parameters, sizeof parameters);
    atomic_store(&asked, 0);
    atomic_store(&answered, 0);
    uint32_t id = (uint32_t)info->cpu[index];
    cpus[index].apic = id;
    started = index + 1;
    apic_send(id, 0x4500); // INIT
    wait_ns(10000000);
    for (int i = 0; i < 2 && !atomic_load(&claim[index]); i++) {
        apic_send(id, 0x4600 | (uint32_t)(page >> 12)); // start-up
        wait_ns(200000);
    }
    uint64_t end = machine_now() + 5000000000;
    while (!atomic_load(&claim[index])) {
        uint32_t waiting = 0;
        if (machine_now() > end && atomic_compare_exchange_strong(&claim[index], &waiting, 2))
            return false;
    }
    if (!counters_agree())
        return false;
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

#define E_PRESENT UINT64_C(1)
#define E_WRITE UINT64_C(2)
#define E_USER UINT64_C(4)
#define E_WRITE_THROUGH UINT64_C(8)
#define E_NO_CACHE UINT64_C(16)
#define E_LARGE UINT64_C(0x80)
#define E_NO_EXECUTE (UINT64_C(1) << 63)
#define E_ADDRESS UINT64_C(0x000FFFFFFFFFF000)

unsigned machine_pt_levels(void)
{
    return 4;
}

// The upper half is the kernel's, shared by every root.
unsigned machine_pt_user_entries(void)
{
    return 256;
}

void machine_pt_root_init(uint64_t root)
{
    if (!kernel_root)
        return;
    uint64_t *to = machine_phys(root);
    const uint64_t *from = machine_phys(kernel_root);
    for (unsigned i = 256; i < 512; i++)
        to[i] = from[i];
}

// The processor takes the least of all levels: the leaf decides.
uint64_t machine_pte_table(uint64_t pa)
{
    return pa | E_PRESENT | E_WRITE | E_USER;
}

static uint64_t leaf(uint64_t pa, unsigned access, enum pt_type type)
{
    uint64_t e = pa | E_PRESENT;
    if (access & PT_WRITE)
        e |= E_WRITE;
    if (!(access & PT_EXEC))
        e |= E_NO_EXECUTE;
    // Uncached memory is mapped cached here: DMA is coherent (kernel §3.5).
    if (type == PT_DEVICE || type == PT_COMBINE) // no PAT entry for combining yet
        e |= E_WRITE_THROUGH | E_NO_CACHE;
    return e;
}

uint64_t machine_pte_leaf(uint64_t pa, unsigned access, enum pt_type type, bool user)
{
    return leaf(pa, access, type) | (user ? E_USER : 0);
}

uint64_t machine_kernel_leaf(uint64_t pa, unsigned access, enum pt_type type, bool block)
{
    return leaf(pa, access, type) | (block ? E_LARGE : 0);
}

bool machine_pte_user_reachable(uint64_t pte)
{
    return pte & E_USER;
}

uint64_t machine_counter_kind(void)
{
    return 2;
}

bool machine_pte_present(uint64_t pte)
{
    return pte & E_PRESENT;
}

bool machine_pte_is_block(uint64_t pte)
{
    return pte & E_LARGE;
}

uint64_t machine_pte_address(uint64_t pte)
{
    return pte & E_ADDRESS;
}

unsigned machine_pte_access(uint64_t pte)
{
    return PT_READ | (pte & E_WRITE ? PT_WRITE : 0) | (pte & E_NO_EXECUTE ? 0 : PT_EXEC);
}

enum pt_type machine_pte_type(uint64_t pte)
{
    return pte & E_NO_CACHE ? PT_DEVICE : PT_NORMAL;
}

void machine_pt_commit(void)
{
    __asm__ volatile("" : : : "memory");
}
