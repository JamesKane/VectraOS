// SPDX-License-Identifier: BSD-2-Clause
// The first program of the M1 boot tests (M01 exit criteria): it makes domains
// and threads, maps and protects memory, exhausts a budget, faults, sees
// everything reaped, and reports one line for each check.
#include <rt/format.h>
#include <rt/panic.h>
#include <rt/string.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <sys/call.h>

#define PAGE 4096u
#define CHILD_STACK UINT64_C(0x40000000)
#define CHILD_REPORT UINT64_C(0x41000000)
#define COPY_AT UINT64_C(0x50000000)

#define CALL(op, ...) vx_call(VX_OP_##op, __VA_ARGS__)
#define RW (VX_MAP_READ | VX_MAP_WRITE)
#define RX (VX_MAP_READ | VX_MAP_EXEC)

extern const char __image_start[], __text_end[], __data_start[], __image_end[];

static uint64_t self;
static const struct vx_support *support;

// A function a thread starts in: the kernel leaves the stack 16-byte aligned,
// where a C function on amd64 expects it as after a call.
#if defined(__x86_64__)
#define THREAD_ENTRY [[gnu::force_align_arg_pointer]]
#else
#define THREAD_ENTRY
#endif

// ---- reporting ----

static size_t length;
static char line[VX_LOG_TEXT];

static void collect(void *ctx, const char *text, size_t n)
{
    (void)ctx;
    for (size_t i = 0; i < n && length < sizeof line; i++)
        line[length++] = text[i];
}

[[gnu::format(printf, 1, 2)]] static void say(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    length = 0;
    vx_format(collect, nullptr, fmt, ap);
    va_end(ap);
    CALL(log_write, 1, (uintptr_t)line, length, 0, 0, 0);
}

void panic_write(const char *text, size_t n)
{
    CALL(log_write, 0, (uintptr_t)text, n < VX_LOG_TEXT ? n : VX_LOG_TEXT, 0, 0, 0);
}

void panic_halt(void)
{
    CALL(domain_exit, 99, 0, 0, 0, 0, 0);
    for (;;) {
    }
}

static bool failed;

static void expect(bool ok, int at)
{
    if (!ok) {
        say("userboot: line %d failed", at);
        failed = true;
    }
}
#define EXPECT(cond) expect((cond), __LINE__)

static void verdict(const char *name)
{
    say("vx-check: %s %s", name, failed ? "fail" : "pass");
    failed = false;
}

// ---- helpers ----

static uint64_t counter(void)
{
#if defined(__aarch64__)
    uint64_t c;
    __asm__ volatile("isb\n\tmrs %0, cntvct_el0" : "=r"(c));
    return c;
#else
    uint32_t low, high;
    __asm__ volatile("lfence\n\trdtsc" : "=a"(low), "=d"(high));
    return (uint64_t)high << 32 | low;
#endif
}

static uint64_t ticks(unsigned ms)
{
    return support->counter_hz / 1000 * ms;
}

static void yield(void)
{
    CALL(yield, 0, 0, 0, 0, 0, 0);
}

static uint64_t memory(uint64_t pages, uint32_t flags)
{
    struct vx_result r = CALL(mem_create, 0, 0, pages, flags, 0, 0);
    EXPECT(r.status == VX_OK);
    return r.r1;
}

static uint64_t map(uint64_t domain, uint64_t m, uint64_t pages, uint64_t at, unsigned access)
{
    struct vx_result r = CALL(map, domain, m, 0, pages * PAGE, at, access);
    EXPECT(r.status == VX_OK);
    return r.r1;
}

static void unmap(uint64_t at, uint64_t pages)
{
    EXPECT(CALL(unmap, self, at, pages * PAGE, 0, 0, 0).status == VX_OK);
}

static void close(uint64_t handle)
{
    EXPECT(CALL(close, handle, 0, 0, 0, 0, 0).status == VX_OK);
}

static uint64_t context(uint32_t kind, uint32_t priority, uint32_t budget, uint32_t period)
{
    struct vx_result r = CALL(sched_create, kind, priority, 2000, budget, period, 0);
    EXPECT(r.status == VX_OK);
    return r.r1;
}

// A thread of `domain` on a context of its own, started.
static uint64_t thread(uint64_t domain, uint64_t sched, void (*entry)(uint64_t), uint64_t stack_top,
                       uint64_t arg)
{
    struct vx_result r = CALL(thread_create, domain, sched, (uintptr_t)entry, stack_top, arg, 0);
    EXPECT(r.status == VX_OK);
    EXPECT(CALL(thread_start, r.r1, 0, 0, 0, 0, 0).status == VX_OK);
    return r.r1;
}

// ---- a child domain running this same program ----

// Makes memory in the child holding [from, to) of this image, at the same
// addresses, so that the code runs there unchanged.
static void give_part(uint64_t child, const char *from, const char *to, unsigned access)
{
    uint64_t pages = (uint64_t)(to - from) / PAGE;
    if (!pages)
        return;
    uint64_t m = memory(pages, access & VX_MAP_EXEC ? VX_MEM_EXEC : 0);
    uint64_t here = map(self, m, pages, COPY_AT, RW);
    memcpy((void *)here, from, pages * PAGE);
    unmap(here, pages);
    map(child, m, pages, (uintptr_t)from, access);
    close(m);
}

struct report {
    _Atomic uint64_t done, value;
};

static uint64_t child_new(uint64_t budget_pages, uint64_t report)
{
    struct vx_result r = CALL(domain_create, VX_AUTH_LOG, 8, budget_pages, 0, 0, 0);
    EXPECT(r.status == VX_OK);
    uint64_t child = r.r1;
    give_part(child, __image_start, __text_end, RX);
    give_part(child, __text_end, __data_start, VX_MAP_READ);
    give_part(child, __data_start, __image_end, RW);
    uint64_t stack = memory(4, 0);
    map(child, stack, 4, CHILD_STACK, RW);
    close(stack);
    map(child, report, 1, CHILD_REPORT, RW);
    return child;
}

static void child_run(uint64_t child, void (*entry)(uint64_t), uint64_t arg)
{
    uint64_t s = context(VX_SCHED_TIMESHARE, 4, 0, 0);
    uint64_t t = thread(child, s, entry, CHILD_STACK + 4 * PAGE, arg);
    close(t);
    close(s);
}

// Waits for the domain to be dead and returns why.
static struct vx_result wait_dead(uint64_t domain)
{
    uint64_t end = counter() + ticks(10000);
    for (;;) {
        struct vx_result r = CALL(domain_info, domain, 0, 0, 0, 0, 0);
        if (r.status != VX_OK || r.r2 != VX_CAUSE_LIVE || counter() > end)
            return r;
        yield();
    }
}

// ---- what runs in the child ----

THREAD_ENTRY static void child_exhausts(uint64_t unused)
{
    (void)unused;
    struct report *report = (void *)CHILD_REPORT;
    report->value = 0; // its page tables are paid for while there is budget
    uint64_t made = 0;
    struct vx_result r;
    while ((r = CALL(mem_create, 0, 0, 16, VX_MEM_EAGER, 0, 0)).status == VX_OK && made < 10000)
        made++;
    report->value = made;
    report->done = r.status;
    CALL(domain_exit, 5, 0, 0, 0, 0, 0);
}

THREAD_ENTRY static void child_faults(uint64_t address)
{
    *(volatile uint64_t *)address = 1;
    CALL(domain_exit, 0, 0, 0, 0, 0, 0); // not reached
}

THREAD_ENTRY static void child_spins(uint64_t unused)
{
    (void)unused;
    struct report *report = (void *)CHILD_REPORT;
    for (;;)
        atomic_fetch_add(&report->value, 1);
}

// ---- what runs in threads here ----

static _Atomic uint32_t stop, arrived[2], met;
static _Atomic uint64_t spins;

THREAD_ENTRY static void spinner(uint64_t unused)
{
    (void)unused;
    while (!stop)
        spins++;
    CALL(thread_exit, 7, 0, 0, 0, 0, 0);
}

// Two fixed threads of one priority wait for each other: only on two cores at
// once can both arrive.
THREAD_ENTRY static void partner(uint64_t i)
{
    arrived[i] = 1;
    uint64_t end = counter() + ticks(2000);
    while (!arrived[i ^ 1] && counter() < end) {
    }
    if (arrived[i ^ 1])
        met++;
    CALL(thread_exit, 0, 0, 0, 0, 0, 0);
}

static void wait_exit(uint64_t t, uint64_t code)
{
    uint64_t end = counter() + ticks(10000);
    struct vx_result r;
    do {
        r = CALL(thread_info, t, 0, 0, 0, 0, 0);
        yield();
    } while (r.status == VX_OK && r.r1 != VX_THREAD_EXITED && counter() < end);
    EXPECT(r.r1 == VX_THREAD_EXITED && r.r2 == code);
    close(t);
}

// ---- every register across a call ----

// Loads the registers a call must keep from `in`, yields, and stores what they
// hold afterwards to `out`.
void regs_probe(const uint64_t *in, uint64_t *out);

#if defined(__aarch64__)
// x0-x30 at [0..30], v0-v31 at [32..95]. x0-x4 take results and x8 the number.
__asm__(".text\n"
        ".global regs_probe\n"
        "regs_probe:\n"
        "  sub sp, sp, #176\n"
        "  stp x19, x20, [sp, #0]\n"
        "  stp x21, x22, [sp, #16]\n"
        "  stp x23, x24, [sp, #32]\n"
        "  stp x25, x26, [sp, #48]\n"
        "  stp x27, x28, [sp, #64]\n"
        "  stp x29, x30, [sp, #80]\n"
        "  stp d8, d9, [sp, #96]\n"
        "  stp d10, d11, [sp, #112]\n"
        "  stp d12, d13, [sp, #128]\n"
        "  stp d14, d15, [sp, #144]\n"
        "  str x1, [sp, #160]\n"
        "  add x0, x0, #256\n"
        "  .irp n,0,4,8,12,16,20,24,28\n"
        "  ld1 {v\\n\\().2d}, [x0], #16\n"
        "  .endr\n"
        "  sub x0, x0, #128\n"
        "  ldp q0, q1, [x0, #0]\n"
        "  ldp q2, q3, [x0, #32]\n"
        "  ldp q4, q5, [x0, #64]\n"
        "  ldp q6, q7, [x0, #96]\n"
        "  ldp q8, q9, [x0, #128]\n"
        "  ldp q10, q11, [x0, #160]\n"
        "  ldp q12, q13, [x0, #192]\n"
        "  ldp q14, q15, [x0, #224]\n"
        "  ldp q16, q17, [x0, #256]\n"
        "  ldp q18, q19, [x0, #288]\n"
        "  ldp q20, q21, [x0, #320]\n"
        "  ldp q22, q23, [x0, #352]\n"
        "  ldp q24, q25, [x0, #384]\n"
        "  ldp q26, q27, [x0, #416]\n"
        "  ldp q28, q29, [x0, #448]\n"
        "  ldp q30, q31, [x0, #480]\n"
        "  sub x0, x0, #256\n"
        "  ldp x5, x6, [x0, #40]\n"
        "  ldr x7, [x0, #56]\n"
        "  ldp x9, x10, [x0, #72]\n"
        "  ldp x11, x12, [x0, #88]\n"
        "  ldp x13, x14, [x0, #104]\n"
        "  ldp x15, x16, [x0, #120]\n"
        "  ldp x17, x18, [x0, #136]\n"
        "  ldp x19, x20, [x0, #152]\n"
        "  ldp x21, x22, [x0, #168]\n"
        "  ldp x23, x24, [x0, #184]\n"
        "  ldp x25, x26, [x0, #200]\n"
        "  ldp x27, x28, [x0, #216]\n"
        "  ldp x29, x30, [x0, #232]\n"
        "  mov x8, #30\n"
        "  svc #0\n"
        "  ldr x0, [sp, #160]\n"
        "  stp x5, x6, [x0, #40]\n"
        "  str x7, [x0, #56]\n"
        "  stp x9, x10, [x0, #72]\n"
        "  stp x11, x12, [x0, #88]\n"
        "  stp x13, x14, [x0, #104]\n"
        "  stp x15, x16, [x0, #120]\n"
        "  stp x17, x18, [x0, #136]\n"
        "  stp x19, x20, [x0, #152]\n"
        "  stp x21, x22, [x0, #168]\n"
        "  stp x23, x24, [x0, #184]\n"
        "  stp x25, x26, [x0, #200]\n"
        "  stp x27, x28, [x0, #216]\n"
        "  stp x29, x30, [x0, #232]\n"
        "  add x0, x0, #256\n"
        "  stp q0, q1, [x0, #0]\n"
        "  stp q2, q3, [x0, #32]\n"
        "  stp q4, q5, [x0, #64]\n"
        "  stp q6, q7, [x0, #96]\n"
        "  stp q8, q9, [x0, #128]\n"
        "  stp q10, q11, [x0, #160]\n"
        "  stp q12, q13, [x0, #192]\n"
        "  stp q14, q15, [x0, #224]\n"
        "  stp q16, q17, [x0, #256]\n"
        "  stp q18, q19, [x0, #288]\n"
        "  stp q20, q21, [x0, #320]\n"
        "  stp q22, q23, [x0, #352]\n"
        "  stp q24, q25, [x0, #384]\n"
        "  stp q26, q27, [x0, #416]\n"
        "  stp q28, q29, [x0, #448]\n"
        "  stp q30, q31, [x0, #480]\n"
        "  ldp x19, x20, [sp, #0]\n"
        "  ldp x21, x22, [sp, #16]\n"
        "  ldp x23, x24, [sp, #32]\n"
        "  ldp x25, x26, [sp, #48]\n"
        "  ldp x27, x28, [sp, #64]\n"
        "  ldp x29, x30, [sp, #80]\n"
        "  ldp d8, d9, [sp, #96]\n"
        "  ldp d10, d11, [sp, #112]\n"
        "  ldp d12, d13, [sp, #128]\n"
        "  ldp d14, d15, [sp, #144]\n"
        "  add sp, sp, #176\n"
        "  ret\n");

// Every index of `in` that the call must give back.
static bool kept(unsigned i)
{
    return (i >= 5 && i <= 30 && i != 8) || i >= 32;
}
#define LAST_REGISTER 96
#else
// rbx rbp r9 r10 r12-r15 at [0..7], xmm0-15 at [32..63]. rcx and r11 are the
// instruction's; rdi rsi rdx r8 take results.
__asm__(".text\n"
        ".global regs_probe\n"
        "regs_probe:\n"
        "  push %rbx\n  push %rbp\n  push %r12\n  push %r13\n  push %r14\n  push %r15\n"
        "  push %rsi\n"
        "  .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15\n"
        "  movdqu 256+16*\\n(%rdi), %xmm\\n\n"
        "  .endr\n"
        "  mov 0(%rdi), %rbx\n  mov 8(%rdi), %rbp\n  mov 16(%rdi), %r9\n"
        "  mov 24(%rdi), %r10\n  mov 32(%rdi), %r12\n  mov 40(%rdi), %r13\n"
        "  mov 48(%rdi), %r14\n  mov 56(%rdi), %r15\n"
        "  mov $30, %eax\n"
        "  syscall\n"
        "  pop %rax\n"
        "  mov %rbx, 0(%rax)\n  mov %rbp, 8(%rax)\n  mov %r9, 16(%rax)\n"
        "  mov %r10, 24(%rax)\n  mov %r12, 32(%rax)\n  mov %r13, 40(%rax)\n"
        "  mov %r14, 48(%rax)\n  mov %r15, 56(%rax)\n"
        "  .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15\n"
        "  movdqu %xmm\\n, 256+16*\\n(%rax)\n"
        "  .endr\n"
        "  pop %r15\n  pop %r14\n  pop %r13\n  pop %r12\n  pop %rbp\n  pop %rbx\n"
        "  ret\n");

static bool kept(unsigned i)
{
    return i < 8 || i >= 32;
}
#define LAST_REGISTER 64
#endif

static _Atomic uint32_t registers_lost;

// Its own values in every register, many times, while others do the same.
THREAD_ENTRY static void register_thread(uint64_t seed)
{
    uint64_t in[96], out[96];
    for (int round = 0; round < 200; round++) {
        for (unsigned i = 0; i < 96; i++) {
            in[i] = (seed << 56) + ((uint64_t)round << 32) + i * UINT64_C(0x01010101) + 1;
            out[i] = 0;
        }
        regs_probe(in, out);
        for (unsigned i = 0; i < 96; i++) {
            if (kept(i) && i < LAST_REGISTER && in[i] != out[i])
                registers_lost++;
        }
    }
    CALL(thread_exit, 0, 0, 0, 0, 0, 0);
}

// ---- the checks ----

static void check_handles(void)
{
    uint64_t m = memory(4, 0);
    struct vx_result r = CALL(info, m, 0, 0, 0, 0, 0);
    EXPECT(r.status == VX_OK && r.r1 == VX_KIND_MEMORY && r.r3 == 4);
    r = CALL(copy, m, VX_R_INSPECT, 0, 0, 0, 0);
    EXPECT(r.status == VX_OK);
    EXPECT(CALL(map, self, r.r1, 0, PAGE, 0, VX_MAP_READ).status == VX_NO_RIGHTS);
    close(r.r1);
    close(m);
    EXPECT(CALL(info, m, 0, 0, 0, 0, 0).status == VX_BAD_HANDLE);
    verdict("abi.handles");
}

static void check_memory(void)
{
    uint64_t m = memory(64, 0);
    EXPECT(CALL(map, self, m, 0, PAGE, 0, RW | VX_MAP_EXEC).status == VX_INVALID);
    volatile uint8_t *p = (void *)map(self, m, 64, 0, RW);
    for (unsigned i = 0; i < 64; i++) {
        EXPECT(p[i * PAGE] == 0);
        p[i * PAGE] = (uint8_t)i;
    }
    EXPECT(CALL(protect, self, (uintptr_t)p, 64 * PAGE, VX_MAP_READ, 0, 0).status == VX_OK);
    for (unsigned i = 0; i < 64; i++)
        EXPECT(p[i * PAGE] == (uint8_t)i);
    EXPECT(CALL(protect, self, (uintptr_t)p, PAGE, RW, 0, 0).status == VX_OK);
    p[0] = 200;
    unmap((uintptr_t)p, 64);
    close(m);

    struct vx_result r = CALL(mem_create, 0, 0, 0, VX_MEM_RESIZABLE, 4096, 0);
    EXPECT(r.status == VX_OK);
    uint64_t grows = r.r1;
    EXPECT(CALL(mem_resize, grows, 1000, 0, 0, 0, 0).status == VX_OK);
    p = (void *)map(self, grows, 4096, 0, RW);
    for (unsigned i = 0; i < 1000; i += 7)
        p[i * PAGE] = 1;
    r = CALL(mem_resize, grows, 2, 0, 0, 0, 0);
    EXPECT(r.status == VX_OK && r.r1 == 1000);
    EXPECT(p[0] == 1);
    unmap((uintptr_t)p, 4096);
    close(grows);

    uint64_t eager = memory(600, VX_MEM_EAGER);
    close(eager);
    verdict("memory.map-protect-resize");
}

// Code written through one mapping runs through another.
static void check_exec(void)
{
    uint64_t m = memory(1, VX_MEM_EXEC);
    uint32_t *w = (void *)map(self, m, 1, 0, RW);
#if defined(__aarch64__)
    w[0] = 0x52800540; // mov w0, #42
    w[1] = 0xd65f03c0; // ret
#else
    w[0] = 0x00002ab8; // mov eax, 42
    w[1] = 0x0000c300; // ret
#endif
    int (*fn)(void) = (void *)map(self, m, 1, 0, RX);
    EXPECT(fn() == 42);
    unmap((uintptr_t)w, 1);
    unmap((uintptr_t)fn, 1);
    close(m);
    verdict("memory.publish-code");
}

static void check_budget(uint64_t report_memory, struct report *report)
{
    report->done = report->value = 0;
    uint64_t child = child_new(512, report_memory);
    child_run(child, child_exhausts, 0);
    struct vx_result r = wait_dead(child);
    EXPECT(r.r2 == VX_CAUSE_EXIT && r.r1 == 5);
    EXPECT(report->done == VX_BUDGET && report->value > 0 && report->value < 32);
    close(child);
    verdict("domain.budget");
}

static void check_fault(uint64_t report_memory)
{
    uint64_t child = child_new(512, report_memory);
    child_run(child, child_faults, 0x60000000);
    struct vx_result r = wait_dead(child);
    EXPECT(r.r2 == VX_CAUSE_FAULT && r.r1 == (VX_END_FAULT | VX_FAULT_UNMAPPED));
    close(child);
    // Kernel memory is not the program's to read.
    child = child_new(512, report_memory);
    child_run(child, child_faults, UINT64_C(0xFFFFFFC000080000));
    r = wait_dead(child);
    EXPECT(r.r2 == VX_CAUSE_FAULT);
    close(child);
    verdict("domain.fault");
}

// A child that spins, killed: its threads end wherever they are.
static void check_kill(uint64_t report_memory, struct report *report)
{
    for (int i = 0; i < 12; i++) {
        report->value = 0;
        uint64_t child = child_new(512, report_memory);
        for (int k = 0; k < 6; k++)
            child_run(child, child_spins, 0);
        if (i % 3 == 0) {
            uint64_t end = counter() + ticks(5000);
            while (!report->value && counter() < end)
                yield();
            EXPECT(report->value != 0);
        }
        EXPECT(CALL(domain_kill, child, 3, 0, 0, 0, 0).status == VX_OK);
        struct vx_result r = wait_dead(child);
        EXPECT(r.r2 == VX_CAUSE_KILLED && r.r1 == 3);
        close(child);
    }
    verdict("domain.kill");
}

// Every frame a domain used comes back.
static void check_reap(uint64_t report_memory, struct report *report)
{
    uint64_t free_before = 0;
    for (int round = 0; round < 3; round++) {
        uint64_t child = child_new(512, report_memory);
        child_run(child, child_exhausts, 0);
        (void)wait_dead(child);
        close(child);
        // Reclaim is a step a tick: give it time.
        uint64_t end = counter() + ticks(round ? 10000 : 500);
        while ((round == 0 || support->frames_free < free_before) && counter() < end)
            yield();
        if (round == 0)
            free_before = support->frames_free; // the pools have grown
    }
    EXPECT(support->frames_free >= free_before);
    (void)report;
    verdict("domain.reap-returns-all");
}

static void check_threads(uint64_t stacks_top)
{
    stop = 0;
    uint64_t s = context(VX_SCHED_TIMESHARE, 4, 0, 0);
    uint64_t t = thread(self, s, spinner, stacks_top, 0);
    uint64_t end = counter() + ticks(5000);
    while (!spins && counter() < end)
        yield();
    EXPECT(spins != 0);
    stop = 1;
    wait_exit(t, 7);
    close(s);
    verdict("threads.run");
}

static void check_throttle(uint64_t stacks_top)
{
    stop = 0;
    uint64_t s = context(VX_SCHED_TIMESHARE, 4, 1000, 40000);
    uint64_t t = thread(self, s, spinner, stacks_top, 0);
    uint64_t begin = counter(), end = begin + ticks(400);
    bool seen = false;
    while (counter() < end) {
        struct vx_result r = CALL(thread_info, t, 0, 0, 0, 0, 0);
        seen = seen || r.r1 == VX_THREAD_THROTTLED;
        yield();
    }
    EXPECT(seen);
    // Reported, not judged: no timing decides a run under emulation (F-platform-24).
    struct vx_result r = CALL(thread_info, t, 0, 0, 0, 0, 0);
    uint64_t elapsed_ns = (counter() - begin) / (support->counter_hz / 1000000) * 1000;
    say("userboot: a 1 ms in 40 ms budget used %llu of %llu us", (unsigned long long)(r.r3 / 1000),
        (unsigned long long)(elapsed_ns / 1000));
    stop = 1;
    wait_exit(t, 7);
    close(s);
    verdict("sched.budget-throttles");
}

static void check_cores(uint64_t stacks_top)
{
    EXPECT(support->cores >= 2);
    arrived[0] = arrived[1] = 0;
    met = 0;
    uint64_t s0 = context(VX_SCHED_FIXED, 4, 0, 0), s1 = context(VX_SCHED_FIXED, 4, 0, 0);
    uint64_t a = thread(self, s0, partner, stacks_top, 0);
    uint64_t b = thread(self, s1, partner, stacks_top - 4 * PAGE, 1);
    wait_exit(a, 0);
    wait_exit(b, 0);
    EXPECT(met == 2);
    close(s0);
    close(s1);
    verdict("sched.several-cores");
}

static void check_registers(uint64_t stacks_top)
{
    registers_lost = 0;
    uint64_t s0 = context(VX_SCHED_TIMESHARE, 4, 0, 0), s1 = context(VX_SCHED_TIMESHARE, 4, 0, 0);
    uint64_t a = thread(self, s0, register_thread, stacks_top, 1);
    uint64_t b = thread(self, s1, register_thread, stacks_top - 4 * PAGE, 2);
    wait_exit(a, 0);
    wait_exit(b, 0);
    EXPECT(registers_lost == 0);
    close(s0);
    close(s1);
    verdict("abi.registers");
}

// Nothing privileged can be asked for as the state a thread returns to.
THREAD_ENTRY static void child_steps(uint64_t unused)
{
    (void)unused;
#if defined(__x86_64__)
    // The trap flag set across `syscall`: the kernel must not take the trap,
    // and does not give the flag back.
    __asm__ volatile("mov $23, %%eax\n\t"
                     "pushfq\n\t"
                     "orq $0x100, (%%rsp)\n\t"
                     "popfq\n\t"
                     "syscall\n\t"
                     "nop" ::
                         : "rax", "rcx", "r11", "rdi", "rsi", "rdx", "r8", "memory", "cc");
#endif
    CALL(domain_exit, 8, 0, 0, 0, 0, 0);
}

static void check_return_state(uint64_t stacks_top, uint64_t report_memory)
{
    const uint64_t bad[] = {UINT64_C(0xFFFFFFC000080000), UINT64_C(0xFFFF800000000000),
                            UINT64_C(0x0000800000000000), UINT64_C(0x7F00000000), UINT64_MAX};
    uint64_t s = context(VX_SCHED_TIMESHARE, 4, 0, 0);
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) {
        uint64_t at = bad[i] & ~UINT64_C(15);
        EXPECT(CALL(thread_create, self, s, at, stacks_top, 0, 0).status == VX_INVALID);
        EXPECT(CALL(thread_create, self, s, (uintptr_t)spinner, at, 0, 0).status == VX_INVALID);
        EXPECT(CALL(thread_create, self, s, (uintptr_t)spinner, stacks_top, 0, bad[i]).status ==
               VX_INVALID);
        EXPECT(CALL(thread_set_tls, bad[i], 0, 0, 0, 0, 0).status == VX_INVALID);
    }
    close(s);
    uint64_t child = child_new(512, report_memory);
    child_run(child, child_steps, 0);
    struct vx_result r = wait_dead(child);
    EXPECT(r.r2 == VX_CAUSE_EXIT && r.r1 == 8);
    close(child);
    verdict("threads.return-state");
}

static uint64_t next_random(uint64_t *seed)
{
    *seed ^= *seed << 13;
    *seed ^= *seed >> 7;
    *seed ^= *seed << 17;
    return *seed;
}

// Calls with whatever comes, from a domain that may break only itself.
THREAD_ENTRY static void child_hostile(uint64_t seed)
{
    struct report *report = (void *)CHILD_REPORT;
    const uint64_t odd[] = {0,
                            1,
                            8,
                            4095,
                            4096,
                            UINT32_MAX,
                            UINT64_MAX,
                            UINT64_MAX - 7,
                            CHILD_REPORT,
                            CHILD_REPORT + PAGE - 3,
                            VX_SUPPORT_PAGE,
                            UINT64_C(0x7F00000000) - 1,
                            UINT64_C(0xFFFFFFC000080000),
                            UINT64_C(0xFFFF800000000000)};
    for (int i = 0; i < 20000; i++) {
        uint64_t op = next_random(&seed) % (VX_OP_END + 4);
        if (op == VX_OP_thread_exit || op == VX_OP_domain_exit || op == VX_OP_yield)
            continue;
        uint64_t a[6];
        for (int k = 0; k < 6; k++) {
            uint64_t n = next_random(&seed);
            a[k] = n % 3 == 0 ? n % 64 : n % 3 == 1 ? odd[n / 3 % (sizeof odd / sizeof *odd)] : n;
        }
        // A new thread would start somewhere arbitrary and end the run early.
        if (op == VX_OP_thread_create)
            a[2] = 0;
        vx_call((enum vx_op)op, a[0], a[1], a[2], a[3], a[4], a[5]);
    }
    report->done = 1;
    CALL(domain_exit, 6, 0, 0, 0, 0, 0);
}

static void check_hostile(uint64_t report_memory, struct report *report)
{
    const uint64_t bad[] = {0, VX_SUPPORT_PAGE + 3 * PAGE, UINT64_C(0xFFFFFFC000080000),
                            UINT64_C(0xFFFF800000000000), UINT64_MAX - 3};
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) {
        EXPECT(CALL(log_write, 1, bad[i], 8, 0, 0, 0).status == VX_INVALID);
        EXPECT(CALL(random_read, bad[i], 8, 0, 0, 0, 0).status == VX_INVALID);
    }
    report->done = 0;
    uint64_t child = child_new(512, report_memory);
    child_run(child, child_hostile, UINT64_C(0x9E3779B97F4A7C15));
    struct vx_result r = wait_dead(child);
    EXPECT(r.r2 == VX_CAUSE_EXIT && r.r1 == 6 && report->done == 1);
    close(child);
    verdict("abi.hostile-arguments");
}

THREAD_ENTRY static void yields_and_leaves(uint64_t n)
{
    for (uint64_t i = 0; i < n % 5; i++)
        yield();
    CALL(thread_exit, n, 0, 0, 0, 0, 0);
}

// Threads made, run and ended on every core at once.
static void check_churn(uint64_t stacks_top)
{
    for (int round = 0; round < 40; round++) {
        uint64_t s[6], t[6];
        for (int i = 0; i < 6; i++) {
            s[i] = context(VX_SCHED_TIMESHARE, 4, 0, 0);
            t[i] = thread(self, s[i], yields_and_leaves, stacks_top - (uint64_t)i * PAGE,
                          (uint64_t)(round + i));
        }
        for (int i = 0; i < 6; i++) {
            wait_exit(t[i], (uint64_t)(round + i));
            close(s[i]);
        }
    }
    verdict("sched.create-yield-exit");
}

// Reads one address for as long as it may. `done` counts values that were not
// the ones it was given.
THREAD_ENTRY static void child_hammers(uint64_t address)
{
    struct report *report = (void *)CHILD_REPORT;
    for (;;) {
        uint64_t seen = *(volatile uint64_t *)address;
        if (seen != 1)
            atomic_fetch_add(&report->done, 1);
        atomic_fetch_add(&report->value, 1);
    }
}

// Unmapped under a reader on another core, then the frame used again: the
// reader faults and never sees the new contents.
static void check_shootdown(uint64_t report_memory, struct report *report)
{
    const uint64_t at = UINT64_C(0x43000000);
    for (int round = 0; round < 8; round++) {
        report->done = report->value = 0;
        uint64_t child = child_new(512, report_memory);
        uint64_t m = memory(1, 0);
        uint64_t *here = (void *)map(self, m, 1, 0, RW);
        here[0] = 1;
        unmap((uintptr_t)here, 1);
        map(child, m, 1, at, VX_MAP_READ);
        child_run(child, child_hammers, at);
        uint64_t end = counter() + ticks(5000);
        while (report->value < 1000 && counter() < end)
            yield();
        EXPECT(report->value >= 1000);
        EXPECT(CALL(unmap, child, at, PAGE, 0, 0, 0).status == VX_OK);
        close(m);
        uint64_t next = memory(1, VX_MEM_EAGER);
        here = (void *)map(self, next, 1, 0, RW);
        here[0] = 2;
        struct vx_result r = wait_dead(child);
        EXPECT(r.r2 == VX_CAUSE_FAULT && r.r1 == (VX_END_FAULT | VX_FAULT_UNMAPPED));
        EXPECT(report->done == 0);
        unmap((uintptr_t)here, 1);
        close(next);
        close(child);
    }
    verdict("memory.shootdown");
}

// User mode may not ask where the descriptor tables are (F-kernel-23): shown
// where the processor has UMIP.
#if defined(__x86_64__)
THREAD_ENTRY static void child_asks(uint64_t unused)
{
    (void)unused;
    uint8_t table[10];
    __asm__ volatile("sgdt %0" : "=m"(table));
    CALL(domain_exit, 0, 0, 0, 0, 0, 0);
}

static void check_umip(uint64_t report_memory)
{
    uint32_t a = 7, b, c = 0, d;
    __asm__ volatile("cpuid" : "+a"(a), "=b"(b), "+c"(c), "=d"(d));
    if (!(c & 1u << 2))
        return; // the scenario with UMIP expects the line
    uint64_t child = child_new(512, report_memory);
    child_run(child, child_asks, 0);
    struct vx_result r = wait_dead(child);
    EXPECT(r.r2 == VX_CAUSE_FAULT);
    close(child);
    verdict("cpu.umip");
}
#endif

// What must be bounded however much there is (F-kernel-12): a domain with its
// mapping and handle tables filled, unmapped in one call and then killed. The
// kernel reports the longest it stayed masked.
static void check_full(uint64_t report_memory, struct report *report)
{
    enum { MAPPINGS = 4096, HANDLES = 8000 };
    uint64_t child = child_new(4096, report_memory);
    report->value = 0;
    child_run(child, child_spins, 0);
    uint64_t m = memory(1, VX_MEM_EAGER);
    for (uint64_t i = 0; i < MAPPINGS; i++)
        map(child, m, 1, UINT64_C(0x60000000) + 2 * i * PAGE, VX_MAP_READ);
    for (int i = 0; i < HANDLES; i++)
        EXPECT(CALL(copy, m, VX_R_INSPECT, child, 0, 0, 0).status == VX_OK);
    EXPECT(
        CALL(unmap, child, UINT64_C(0x60000000), UINT64_C(2) * MAPPINGS * PAGE, 0, 0, 0).status ==
        VX_OK);
    EXPECT(CALL(domain_kill, child, 2, 0, 0, 0, 0).status == VX_OK);
    struct vx_result r = wait_dead(child);
    EXPECT(r.r2 == VX_CAUSE_KILLED);
    close(child);
    close(m);
    uint64_t big = memory(8192, VX_MEM_EAGER);
    close(big);
    verdict("kernel.full-tables");
}

// The record a previous boot left, if this boot found one.
static void check_panic_record(uint64_t handle)
{
    if (!handle)
        return;
    const uint32_t *record = (const void *)map(self, handle, 16, 0, RW);
    EXPECT(record[0] == 0x52505856); // "VXPR"
    unmap((uintptr_t)record, 16);
    close(handle);
    verdict("panic.record-handed-on");
}

// The cheapest call: in, look up the thread, out.
static void bench_null_call(void)
{
    enum { CALLS = 10000 };
    uint64_t best = UINT64_MAX;
    for (int round = 0; round < 8; round++) {
        uint64_t begin = counter();
        for (int i = 0; i < CALLS; i++)
            CALL(thread_self, 0, 0, 0, 0, 0, 0);
        uint64_t took = counter() - begin;
        best = took < best ? took : best;
    }
    say("vx-bench: kernel.null_call %llu ns",
        (unsigned long long)(best * (1000000000 / CALLS) / support->counter_hz));
}

static void check_misc(void)
{
    uint64_t bytes[2] = {0, 0};
    EXPECT(CALL(random_read, (uintptr_t)bytes, sizeof bytes, 0, 0, 0, 0).status == VX_OK);
    EXPECT(bytes[0] || bytes[1]);
    EXPECT(support->abi_stamp == VX_ABI_STAMP);
#if defined(__aarch64__)
    EXPECT(support->counter_kind == 1);
#else
    EXPECT(support->counter_kind == 2);
#endif
    EXPECT(support->frames_time != 0 && support->frames_time <= counter());
    uint64_t busy = 0;
    for (unsigned i = 0; i < support->cores; i++) {
        const volatile struct vx_support_core *c = &support->core[i];
        uint64_t before, ns;
        do {
            before = c->sequence;
            ns = c->busy_ns + c->running;
        } while (before % 2 || before != c->sequence);
        busy += ns;
    }
    EXPECT(busy != 0);
    EXPECT(CALL(protect, self, VX_SUPPORT_PAGE, PAGE, RW, 0, 0).status == VX_INVALID);
    EXPECT(CALL(unmap, self, VX_SUPPORT_PAGE, PAGE, 0, 0, 0).status == VX_INVALID);
    verdict("abi.support-and-random");
}

THREAD_ENTRY [[gnu::section(".text.entry")]] void _start(const struct vx_start *start);

void _start(const struct vx_start *start)
{
    self = start->self_domain;
    support = (const void *)VX_SUPPORT_PAGE;
    say("userboot: up on %llu cores", (unsigned long long)support->cores);

    uint64_t stacks = memory(8, 0);
    uint64_t stacks_top = map(self, stacks, 8, 0, RW) + 8 * PAGE;
    uint64_t report_memory = memory(1, 0);
    struct report *report = (void *)map(self, report_memory, 1, 0, RW);

    check_panic_record(start->panic_record);
    check_handles();
    bench_null_call();
    check_memory();
    check_exec();
    check_misc();
    check_threads(stacks_top);
    check_registers(stacks_top);
    check_return_state(stacks_top, report_memory);
    check_cores(stacks_top);
    check_throttle(stacks_top);
    check_budget(report_memory, report);
    check_fault(report_memory);
    check_kill(report_memory, report);
    check_hostile(report_memory, report);
    check_churn(stacks_top);
    check_shootdown(report_memory, report);
    check_full(report_memory, report);
#if defined(__x86_64__)
    check_umip(report_memory);
#endif
    check_reap(report_memory, report);

    CALL(domain_exit, 0, 0, 0, 0, 0, 0);
    for (;;) {
    }
}
