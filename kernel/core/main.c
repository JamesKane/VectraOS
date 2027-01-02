// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/lease.h>
#include <kbase/window.h>
#include <kbase/domain.h>
#include <kbase/account.h>
#include <kbase/asid.h>
#include <kbase/frame.h>
#include <kbase/heartbeat.h>
#include <kbase/klogring.h>
#include <kbase/random.h>
#include <kbase/sched.h>
#include <kbase/trace.h>
#include <kbase/syscall.h>
#include <kernel/cpu.h>
#include <kernel/kmap.h>
#include <kernel/log.h>
#include <kernel/machine.h>
#include <kernel/panic.h>
#include <kernel/userboot.h>
#include <kernel/warm.h>
#include <rt/inttypes.h>
#include <rt/panic.h>
#include <rt/string.h>
#include <stdatomic.h>

void kernel_main(const struct bootinfo *info);

// True if the command line holds `word` as a whole argument.
static bool has_argument(const char *line, size_t length, const char *word)
{
    size_t n = strlen(word), at = 0;
    while (at < length) {
        while (at < length && line[at] == ' ')
            at++;
        size_t end = at;
        while (end < length && line[end] != ' ')
            end++;
        if (end - at == n && memcmp(line + at, word, n) == 0)
            return true;
        at = end;
    }
    return false;
}

static void verdict(const char *name, bool pass)
{
    klog("vx-check: %s %s\n", name, pass ? "pass" : "fail");
}

static void drain(void)
{
    while (object_work(8, 1)) {
    }
}

// A child domain with memory mapped, written and read, then killed and reaped.
static bool one_life(struct domain *parent)
{
    struct domain *c;
    if (domain_new(parent, 0, 10, 8u << 20, &c) != VX_OK)
        return false;
    struct memory *m;
    uint64_t va = 0, handle;
    static const char text[] = "through the direct map";
    char back[sizeof text];
    const unsigned rw = VX_MAP_READ | VX_MAP_WRITE;
    bool ok = memory_new(c->account, 64, 0, 0, &m) == VX_OK &&
              space_map(&c->space, m, 0, 64, 0, rw, rw, &va) == VX_OK &&
              space_copy_out(&c->space, va + 4090, text, sizeof text) == VX_OK &&
              space_copy_in(&c->space, back, va + 4090, sizeof back) == VX_OK &&
              memcmp(text, back, sizeof text) == 0 &&
              space_fault(&c->space, va + 9 * PAGE_SIZE, VX_MAP_WRITE) == FAULT_DONE &&
              handle_install(&c->handles, &m->object, VX_R_MEMORY_MAP_READ, &handle) == VX_OK;
    domain_kill(c, VX_CAUSE_KILLED, 0);
    drain();
    ok = ok && domain_is_dead(c);
    object_drop(&c->object);
    drain();
    return ok;
}

// Every frame a domain used comes back.
static bool reap_returns_all(void)
{
    struct domain *first;
    if (domain_first(32u << 20, &first) != VX_OK || !one_life(first)) // grows the pools
        return false;
    uint64_t frames = frame_free_count(), used = account_used(first->account);
    for (int i = 0; i < 8; i++) {
        if (!one_life(first))
            return false;
    }
    bool all = frame_free_count() == frames && account_used(first->account) == used;
    domain_kill(first, VX_CAUSE_KILLED, 0);
    drain();
    object_drop(&first->object);
    drain();
    return all;
}

// One line per check, then the end marker (platform §4.6).
static void checks(const struct bootinfo *info)
{
    const struct memory_range *r = machine_phys(info->ranges);
    uint64_t free = 0, previous_end = 0;
    bool sorted = true, kernel_listed = false;
    for (uint32_t i = 0; i < info->range_count; i++) {
        sorted = sorted && r[i].base >= previous_end;
        previous_end = r[i].base + r[i].size;
        if (r[i].kind == MEMORY_FREE)
            free += r[i].size;
        if (r[i].kind == MEMORY_KERNEL && r[i].base == info->kernel_region)
            kernel_listed = true;
    }
    klog("vectra: slot %c%s, %u cpus, %" VX_PRIu64 " MiB free, kernel at %" VX_PRIx64 "\n",
         'a' + (int)info->slot, info->trial ? " (trial)" : "", info->cpus, free >> 20,
         info->kernel_region);
    if (info->warm_boots)
        klog("vectra: warm boot %u\n", info->warm_boots);
#if defined(__aarch64__)
    uint64_t unreached = 0;
    for (uint32_t i = 0; i < info->range_count; i++)
        if (r[i].kind == MEMORY_UNUSABLE && r[i].base >= DIRECT_REACH_ARM64)
            unreached += r[i].size;
    if (unreached)
        klog("vectra: %" VX_PRIu64 " MiB of memory past 256 GiB is not used\n", unreached >> 20);
#endif
    verdict("boot.memory-map", sorted && kernel_listed && free);
    verdict("boot.clock", info->counter_hz && info->utc_seconds);
    verdict("memory.write-xor-execute", kmap_check(info));
    verdict("objects.reap-returns-all", reap_returns_all());
}

// Kept back from the first domain for the kernel's own use.
#define RESERVE_BYTES (UINT64_C(16) << 20)

static const struct bootinfo *boot;
static struct vx_support *support;
static uint64_t entered_ns; // when the kernel was
static bool tracing;

// The watchdog, armed before the kernel is entered, is also refreshed at the
// points the boot core's own start passes: a stage can be 4.29 s (platform
// §4.5). A boot that stops between two is reset.

// The watchdog is refreshed by the boot core, at most once a second, and only
// while every other core keeps coming back to the kernel or is idle and, while
// the boot is unconfirmed, the supervisor's heartbeat arrives (kernel §4.5).
// The heartbeat's gate is judged, and its refusal said, with no watchdog too.
static _Atomic uint64_t beats[VX_CORES_MAX];
static _Atomic bool idling[VX_CORES_MAX];
static bool heartbeat_open; // the boot core's

static void watchdog_tick(unsigned core)
{
    atomic_fetch_add_explicit(&beats[core], 1, memory_order_relaxed);
    if (core)
        return;
    static uint64_t seen[VX_CORES_MAX], at, judged;
    uint64_t now = machine_now();
    if (now - judged >= 1000000000) {
        judged = now;
        enum heartbeat_gate gate = heartbeat_gate(now);
        if (gate == HEARTBEAT_REFUSED)
            klog("vectra: watchdog: not refreshed, no heartbeat from the supervisor\n");
        else if (gate == HEARTBEAT_RESTORED)
            klog("vectra: watchdog: the heartbeat is back\n");
        heartbeat_open = gate == HEARTBEAT_OPEN || gate == HEARTBEAT_RESTORED;
    }
    if (!machine_watchdog_present() || !heartbeat_open || now - at < 1000000000)
        return;
    for (unsigned i = 1; i < sched_cores(); i++) {
        uint64_t beat = atomic_load(&beats[i]);
        if (beat == seen[i] && !atomic_load(&idling[i]))
            return; // stuck: let it bite
        seen[i] = beat;
    }
    at = now;
    machine_watchdog_refresh();
}

// How long a core ran with interrupts masked, from its way in to its way out
// or back to idle (F-kernel-12). Reported, not judged: emulation decides it.
static uint64_t entered_at[VX_CORES_MAX];
static _Atomic uint64_t masked_max;

void kernel_entered(void)
{
    entered_at[machine_core()] = machine_now();
}

static void leaving(unsigned core)
{
    if (!entered_at[core])
        return;
    uint64_t took = machine_now() - entered_at[core];
    entered_at[core] = 0;
    uint64_t max = atomic_load(&masked_max);
    while (took > max && !atomic_compare_exchange_weak(&masked_max, &max, took)) {
    }
}

// A fault's record is looked for as it is reported: the rings keep only the
// last events, and later ones push it out.
static _Atomic bool fault_traced;

// What a traced run must have recorded: switches and interrupts, which never
// stop, and the faults it provoked.
static bool traced(void)
{
    static struct trace_record records[TRACE_SLOTS];
    uint32_t kinds = 0;
    for (unsigned core = 0; core < sched_cores(); core++) {
        size_t n = trace_read(core, records, TRACE_SLOTS);
        for (size_t i = 0; i < n; i++)
            kinds |= 1u << records[i].kind;
    }
    uint32_t want = 1u << TRACE_SWITCH | 1u << TRACE_IRQ;
    return (kinds & want) == want && atomic_load(&fault_traced);
}

// The first domain is gone: the system is over.
static void first_ended(uint32_t cause, uint64_t code)
{
    klog("vx-bench: kernel.masked_max %" VX_PRIu64 " ns\n", atomic_load(&masked_max));
    verdict("userboot.exit", cause == VX_CAUSE_EXIT && !code);
    if (tracing)
        verdict("trace.records", traced());
    klog("vx-check: end\n");
    // A system nothing has confirmed that fails is reset, not powered off: the
    // firmware then chooses what boots (platform §4.2).
    if ((boot->trial || boot->warm_boots) && !boot_confirmed() &&
        (cause != VX_CAUSE_EXIT || code)) {
        klog("vectra: an unconfirmed system failed: resetting\n");
        machine_power_down(false);
    }
    machine_off();
}

static void faulted(uint64_t thread, uint32_t kind, uint64_t va, uint64_t pc)
{
    klog("vectra: thread %" VX_PRIu64 " faults, kind %u at %" VX_PRIx64 ", pc %" VX_PRIx64 "\n",
         thread, kind, va, pc);
    // A page refused is a budget that is full or no frame free: say which. The
    // faulting thread is the current one.
    if (kind == VX_FAULT_NO_MEMORY) {
        const struct account *account = sched_current()->domain->account;
        klog("vectra: no memory: its domain has %" VX_PRIu64 " of %" VX_PRIu64
             " KiB used, %" VX_PRIu64 " frames are free\n",
             account_used(account) / 1024, account_limit(account) / 1024, frame_free_count());
    }
    // This core's last events: interrupts are masked, so the fault is among them.
    struct trace_record last[4];
    size_t n = trace_read(machine_core(), last, 4);
    for (size_t i = 0; i < n; i++) {
        if (last[i].kind == TRACE_FAULT && last[i].a == va && last[i].b == pc)
            atomic_store(&fault_traced, true);
    }
}

void kernel_run(void)
{
    unsigned core = machine_core();
    static atomic_flag first = ATOMIC_FLAG_INIT;
    for (;;) {
        machine_park_if_stopped();
        watchdog_tick(core);
        atomic_store((_Atomic uint64_t *)&support->frames_free, frame_free_count());
        atomic_store((_Atomic uint64_t *)&support->frames_time, machine_ticks());
        struct thread *t = sched_next();
        if (t) {
            if (!atomic_flag_test_and_set(&first))
                klog("vx-bench: boot.userboot %" VX_PRIu64 " us\n",
                     (machine_now() - entered_ns) / 1000);
            leaving(core);
            machine_enter(t);
        }
        atomic_store(&idling[core], true);
        leaving(core);
        machine_idle();
        kernel_entered();
        atomic_fetch_add((_Atomic uint64_t *)&support->idle_wakeups, 1); // idle.wakeups
        atomic_store(&idling[core], false);
    }
}

void kernel_secondary(unsigned index)
{
    // The boot core waits for this one before starting the next.
    machine_core_start(boot, index, kmap_stack_top(index));
    kernel_run();
}

static void start_cores(const struct bootinfo *info)
{
    unsigned n = info->cpus < VX_CORES_MAX ? info->cpus : VX_CORES_MAX;
    for (unsigned i = 1; i < n; i++) {
        uint64_t stack = kmap_stack(i);
        if (!stack || !machine_core_boot(info, i, stack)) {
            klog("vectra: core %u did not start\n", i);
            machine_watchdog_refresh(); // the wait used up most of a stage
            break;
        }
        sched_add_core();
        machine_watchdog_refresh();
    }
}

// A ring for each core, and the kinds M1 has.
static bool trace_start(unsigned cores)
{
    unsigned order = 0;
    while ((PAGE_SIZE << order) < trace_bytes())
        order++;
    for (unsigned i = 0; i < cores; i++) {
        uint64_t pa = frame_alloc(order);
        if (!pa || !trace_init(i, machine_phys(pa)))
            return false;
    }
    atomic_store(&trace_mask, 1u << TRACE_SWITCH | 1u << TRACE_IRQ | 1u << TRACE_FAULT);
    return true;
}

// The end of the highest RAM, which bounds what a device may be given.
static uint64_t ram_top(const struct memory_range *ranges, uint32_t count)
{
    uint64_t top = 0;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t kind = ranges[i].kind;
        if ((kind == MEMORY_FREE || kind == MEMORY_KERNEL || kind == MEMORY_BOOTFS ||
             kind == MEMORY_KEPT) &&
            ranges[i].base + ranges[i].size > top)
            top = ranges[i].base + ranges[i].size;
    }
    return top;
}

static void support_init(const struct bootinfo *info)
{
    // As many pages as the cores' entries need (F-kernel-21).
    size_t bytes = sizeof *support + info->cpus * sizeof support->core[0];
    unsigned pages = (unsigned)((bytes + PAGE_SIZE - 1) / PAGE_SIZE), order = 0;
    while (1u << order < pages)
        order++;
    uint64_t pa = frame_alloc(order);
    if (!pa)
        panic("no support page");
    support = machine_phys(pa);
    support->abi_stamp = VX_ABI_STAMP;
    support->counter_hz = info->counter_hz;
    support->counter_kind = machine_counter_kind();
    support->utc_seconds = info->utc_seconds;
    support->utc_counter = info->counter_at_utc;
    support->frames_total = frame_total();
    uint64_t frames[3];
    for (unsigned i = 0; i < pages && i < 3; i++)
        frames[i] = pa + i * (uint64_t)PAGE_SIZE;
    domain_support(frames, pages);
    sched_report(support->core);
}

// A panic when a program says so, with its devices at work.
static void driven(const char *text, size_t length)
{
    if (length == 15 && !memcmp(text, "test: panic.now", 15))
        panic("test.panic: driven");
}

// The kernel touches the first program's memory, which its protections forbid
// (F-kernel-23): the panic shows that they are on.
static void provoke(const char *line, size_t size, struct domain *first)
{
    bool read = has_argument(line, size, "test.panic=user-read");
    bool run = has_argument(line, size, "test.panic=user-exec");
    if (!read && !run)
        return;
    uint64_t at = read ? VX_USERBOOT_START : VX_USERBOOT_IMAGE;
    // Present in the tables, so that what stops the access is the protection.
    if (space_fault(&first->space, at, read ? VX_MAP_READ : VX_MAP_EXEC) != FAULT_DONE)
        panic("test.panic: the page cannot be faulted in");
    machine_space_switch(&first->space);
    if (read)
        (void)*(const volatile char *)at;
    else
        ((void (*)(void))at)();
    klog("vectra: user memory was not protected from the kernel\n");
}

// The kernel's own devices, which no lease gives: interrupt controllers, the
// console, the watchdog, and configuration space of a bus no MCFG entry
// decodes. IOMMU units are added as machine_iommu finds them.
static void forbid_windows(const struct bootinfo *info)
{
    window_forbid(info->gicd, 0x10000);
    window_forbid(info->gicr, info->gicr_length);
    window_forbid(info->its, 0x20000);
    window_forbid(info->lapic, PAGE_SIZE);
    window_forbid(info->ioapic, PAGE_SIZE);
    window_forbid(info->watchdog_control, PAGE_SIZE);
    window_forbid(info->watchdog_refresh, PAGE_SIZE);
    if (info->console.kind == CONSOLE_PL011 || info->console.kind == CONSOLE_16550_MMIO)
        window_forbid(info->console.base / PAGE_SIZE * PAGE_SIZE, PAGE_SIZE);
    static struct window_config config[BOOTINFO_ECAMS];
    static struct vx_range undecoded[2 * BOOTINFO_ECAMS];
    for (uint32_t i = 0; i < info->ecams; i++) {
        config[i] = (struct window_config){info->ecam[i].base, info->ecam[i].first_bus,
                                           info->ecam[i].last_bus};
        window_decoded(config[i].base + ((uint64_t)config[i].first_bus << 20),
                       (uint64_t)(config[i].last_bus - config[i].first_bus + 1) << 20);
    }
    uint32_t n = window_undecoded(config, info->ecams, undecoded);
    for (uint32_t i = 0; i < n; i++)
        window_forbid(undecoded[i].base, undecoded[i].length);
}

void kernel_main(const struct bootinfo *info)
{
    machine_cpu_init(0);
    machine_console_init(info);
    entered_ns = machine_now();
    // A record from another build of the boot stage is not interpreted.
    if (info->magic != BOOTINFO_MAGIC || info->size != sizeof *info || info->stamp != VX_BOOT_STAMP)
        panic("the boot stage does not match this kernel");
    boot = info;
    // An unconfirmed boot's panic resets from the start (platform §4.2).
    if (info->trial || info->warm_boots)
        panic_resets();
    if (has_argument(machine_phys(info->command_line.address), info->command_line.size,
                     "test.reset2"))
        machine_reset_keeps_memory();
    warm_init(info);

    const struct memory_range *ranges = machine_phys(info->ranges);
    if (!frame_init(ranges, info->range_count))
        panic("no memory to manage");
    if (!kmap_init(info, ranges))
        panic("no memory for the kernel's tables");
    machine_watchdog_refresh(); // mapped from here
    const char *line = machine_phys(info->command_line.address);
    size_t line_size = info->command_line.size;
    // An unconfirmed boot's panic resets too, by panic_resets above: a trial
    // that dies must give its tries up (platform §4.2).
    bool died_before = panic_init(info, has_argument(line, line_size, "panic.reset=1"));
    if (died_before)
        verdict("panic.record", true);
    if (has_argument(line, line_size, "test.panic=early"))
        panic("test.panic: a kernel that does not boot");
    memory_register();
    domain_register();
    thread_register();
    sync_register();
    lease_platform(info->rsdp);
    window_platform(ranges, info->range_count, info->framebuffer.base, info->framebuffer.size);
    forbid_windows(info);
    sched_init(1);
    asid_init(machine_asids());
    if (info->entropy_bytes)
        random_add(info->entropy, info->entropy_bytes, true);
    uint64_t words[4];
    size_t got = 0;
    while (got < 4 && machine_random(&words[got]))
        got++;
    if (got)
        random_add(words, got * sizeof words[0], got == 4);
    if (!random_ready())
        klog("vectra: no entropy: none from firmware or the processor\n");
    // The seed is used once: a warm boot hands on a fresh one.
    memset(machine_phys(info->kernel_region + KERNEL_REGION_BOOTINFO +
                        offsetof(struct bootinfo, entropy)),
           0, sizeof info->entropy);
    uint64_t now = machine_now();
    random_add(&now, sizeof now, false);
    fault_report = faulted;
    log_echo = klog_line;
    support_init(info);

    // The harness's negative control: a run that must be judged a failure.
    if (has_argument(line, line_size, "test.control=panic"))
        panic("the harness control");
    machine_watchdog_refresh(); // an earlier panic's record was printed
    checks(info);
    machine_watchdog_refresh();

    uint64_t stack = kmap_stack(0);
    if (!stack)
        panic("no kernel stack");
    machine_core_start(info, 0, stack);
    // Before the first program: a stream's claim looks for its unit.
    bool confined = machine_iommu(info, ram_top(ranges, info->range_count));
    if (info->iort.address)
        verdict("hardware.iommu", confined);
    machine_watchdog_refresh();
    int message = machine_msi_test();
    if (message >= 0)
        verdict("hardware.message", message);
    start_cores(info);
    support->cores = sched_cores();
    if (info->cpus_left_out)
        klog("vectra: %u cpus past the limit are not used\n", info->cpus_left_out);
    tracing = has_argument(line, line_size, "trace=1") && trace_start(sched_cores());
    // A trial and a warm boot are unconfirmed (platform §4.2): a trial until the
    // launcher says it is committed (vx_boot_confirm), a warm boot for good.
    // test.unconfirmed shows the gate on any boot.
    bool unconfirmed =
        info->trial || info->warm_boots || has_argument(line, line_size, "test.unconfirmed");
    heartbeat_init(unconfirmed, entered_ns);
    if (info->warm_boots)
        heartbeat_warm_boot();
    // The board's watchdog reset, and an unconfirmed boot expiring.
    if (has_argument(line, line_size, "test.mute"))
        heartbeat_mute();
    heartbeat_open = !unconfirmed;
    if (machine_watchdog_present() || unconfirmed)
        sched_keep_ticking(500000000);

    struct domain *first;
    uint64_t budget = frame_free_count() * PAGE_SIZE - RESERVE_BYTES;
    if (domain_first(budget, &first) != VX_OK || log_init(first->account) != VX_OK)
        panic("no first domain");
    domain_first_ended = first_ended;
    if (!userboot_start(info, first, died_before))
        panic("userboot cannot be started");
    if (!died_before) {
        provoke(line, line_size, first);
        if (has_argument(line, line_size, "test.panic=driven"))
            syscall_logged = driven;
    }
    object_drop(&first->object); // it holds itself until it ends
    machine_watchdog_refresh();
    // Once, with the other cores running: they have to be stopped.
    if (!died_before && has_argument(line, line_size, "test.panic=once"))
        panic("test.panic: provoked");
    machine_start_running(stack);
}
