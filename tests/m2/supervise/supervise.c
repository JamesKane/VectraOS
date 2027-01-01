// SPDX-License-Identifier: BSD-2-Clause
// A supervisor (M2 exit criteria): it launches itself as children, serves their
// faults, holds one with the debugger, and receives each end with code, cause,
// CPU time and pages. Exits 0 if all is well.
#include <bootimg/bootimg.h>
#include <launch/launch.h>
#include <rt/string.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)
// A deadline for what is bound to happen: a timer is armed, as the calls under
// test expect, but beyond the runner's own limit, which is the only watchdog.
// A slow machine ends no wait.
#define NEVER_MS UINT64_C(3600000)
// Where a child touches memory it was not given: the same in every child.
#define HOLE UINT64_C(0x20000000)
#define NOWHERE UINT64_C(0x21000000)
#define RESUMED 42
#define DEBUGGED 43

static unsigned failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("supervise-test: line %d failed", __LINE__);                                  \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static uint64_t now(void)
{
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    uint64_t ticks, hz = support->counter_hz;
#if defined(__aarch64__)
    __asm__ volatile("isb; mrs %0, cntvct_el0" : "=r"(ticks));
#else
    uint32_t low, high;
    __asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high));
    ticks = (uint64_t)high << 32 | low;
#endif
    return ticks / hz * UINT64_C(1000000000) + ticks % hz * UINT64_C(1000000000) / hz;
}

// ---- the children ----

#if defined(__x86_64__)
#define ENTERED [[gnu::force_align_arg_pointer]]
#else
#define ENTERED
#endif
#define GO ((enum vx_startup_type)100) // the signal a child waits on first

// Where a fault is resumed, or a debugger sends the thread: both are the same
// program at the same address, so the supervisor can name them.
ENTERED [[noreturn]] static void resumed_here(void)
{
    vx_domain_exit(RESUMED);
}

ENTERED [[noreturn]] static void sent_here(void)
{
    vx_domain_exit(DEBUGGED);
}

static void poke(uint64_t at)
{
    *(volatile uint64_t *)(uintptr_t)at = 1;
}

// Reads what the supervisor put under the hole, counts until it is changed,
// then faults for good.
static int child_debugged(void)
{
    volatile uint64_t *word = (volatile uint64_t *)(uintptr_t)HOLE;
    if (word[0] != 5)
        return 1;
    while (word[0] == 5)
        word[1]++;
    if (word[0] != 6)
        return 2;
    poke(NOWHERE);
    return 3;
}

static int child_spins(void)
{
    volatile uint64_t *word = (volatile uint64_t *)(uintptr_t)HOLE;
    for (;;)
        word[1]++;
}

static bool is(const char *a, const char *b)
{
    return strlen(a) == strlen(b) && !memcmp(a, b, strlen(a));
}

static int child(const char *name)
{
    // Not before the supervisor has bound and watched this domain: they run at
    // one priority, so this one may be first to the processor.
    uint64_t bits;
    if (vx_signal_wait(vx_startup_handle(GO), 1, now() + NEVER_MS * MS, 0, &bits) != VX_OK)
        return 98;
    if (is(name, "exits")) {
        for (uint64_t end = now() + 5 * MS; now() < end;) {
        }
        return 7;
    }
    if (is(name, "crashes")) {
        poke(NOWHERE);
        return 1;
    }
    if (is(name, "debugged"))
        return child_debugged();
    if (is(name, "spins"))
        return child_spins();
    return 99;
}

// ---- the supervisor ----

static const void *self_elf;
static size_t self_size;
static struct handle faults, ends;

static void find_self(void)
{
    struct handle image = vx_startup_handle(VX_START_BOOT_IMAGE);
    struct vx_info_result info;
    EXPECT(vx_info(image, &info) == VX_OK);
    uint64_t at = 0;
    EXPECT(vx_map(vx_self(), image, 0, info.a * VX_PAGE_SIZE, 0, VX_MAP_READ, &at) == VX_OK);
    struct bootimg_entry entry;
    EXPECT(bootimg_find((const void *)at, info.a * VX_PAGE_SIZE, "supervise-test", &entry));
    self_elf = entry.data;
    self_size = entry.size;
}

// A child, watched; with `bound`, its faults come here.
static struct handle start(const char *name, uint64_t cookie, bool bound)
{
    struct handle go = {};
    EXPECT(vx_signal_create(&go) == VX_OK);
    const struct vx_grant_spec grant = {GO, go, VX_R_SIGNAL_WAIT};
    const struct vx_program program = {.elf = self_elf,
                                       .elf_size = self_size,
                                       .name = name,
                                       .authorities = VX_AUTH_LOG,
                                       .max_priority = 32,
                                       .budget_pages = 1024,
                                       .grants = &grant,
                                       .grant_count = 1};
    struct handle domain = {};
    const char *why = "";
    enum vx_status status = vx_launch(vx_self(), &program, &domain, &why);
    if (status != VX_OK)
        vx_print("supervise-test: launch: %s answered %u", why, status);
    EXPECT(status == VX_OK);
    if (bound)
        EXPECT(vx_fault_bind(domain, faults, cookie) == VX_OK);
    EXPECT(vx_domain_watch(domain, ends, cookie) == VX_OK);
    EXPECT(vx_signal_raise(go, 1) == VX_OK);
    EXPECT(vx_close(&go) == VX_OK);
    return domain;
}

// The notice of the end, and info, which must agree.
static void ended(struct handle domain, uint64_t cookie, uint32_t cause, uint64_t code)
{
    VX_INCOMING(in);
    enum vx_status status = vx_recv(ends, &in, now() + NEVER_MS * MS, 0);
    EXPECT(status == VX_OK);
    if (status != VX_OK)
        return;
    EXPECT(in.flags == VX_RECEIVED_KERNEL && in.cookie == cookie && !in.token.value);
    EXPECT(in.msg.tag == VX_TAG_DOMAIN_GONE && in.msg.words == 3);
    struct vx_info_result info = {};
    EXPECT(vx_info(domain, &info) == VX_OK && info.a == in.msg.word[0]);
    struct vx_domain_status s = {};
    EXPECT(vx_domain_info(domain, &s) == VX_OK);
    EXPECT(in.msg.word[1] == cause && in.msg.word[2] == code);
    EXPECT(s.cause == cause && s.code == code);
    EXPECT(s.cpu_ns > 0 && s.pages > 0);
    vx_print("supervise-test: end %u: cause %u code %llx, %llu us, %llu pages", (unsigned)cookie,
             s.cause, (unsigned long long)s.code, (unsigned long long)(s.cpu_ns / 1000),
             (unsigned long long)s.pages);
}

// The next fault call: its token, and the thread.
static bool fault(struct vx_incoming *in, uint64_t cookie, uint64_t address, struct handle *thread)
{
    enum vx_status status = vx_recv(faults, in, now() + NEVER_MS * MS, 0);
    EXPECT(status == VX_OK);
    if (status != VX_OK)
        return false;
    EXPECT(in->flags == VX_RECEIVED_KERNEL && in->cookie == cookie && in->token.value);
    EXPECT(in->msg.tag == VX_TAG_FAULT && in->msg.words == 9 && in->msg.handles == 1);
    EXPECT(in->msg.word[1] == VX_FAULT_UNMAPPED && in->msg.word[2] == address);
    thread->value = in->msg.word[8];
    return true;
}

static void verdict(struct vx_incoming *in, enum vx_verdict tag, uint64_t word)
{
    const struct vx_msg m = {.tag = tag, .words = 1, .word = {word}};
    EXPECT(vx_reply(&in->token, &m) == VX_OK);
}

static enum vx_status parked_regs(struct handle stop, void *regs)
{
    enum vx_status status;
    uint64_t end = now() + NEVER_MS * MS;
    while ((status = vx_debug_get_regs(stop, regs)) == VX_BUSY && now() < end)
        vx_yield();
    return status;
}

// Memory the child sees at HOLE once the supervisor maps it there.
static volatile uint64_t *hole_memory(struct handle *memory)
{
    uint64_t here = 0;
    EXPECT(vx_mem_create(1, 0, 0, memory) == VX_OK);
    EXPECT(vx_map(vx_self(), *memory, 0, VX_PAGE_SIZE, 0, VX_MAP_READ | VX_MAP_WRITE, &here) ==
           VX_OK);
    return (volatile uint64_t *)(uintptr_t)here;
}

static void fill(struct handle domain, struct handle memory)
{
    uint64_t at = 0;
    EXPECT(vx_map(domain, memory, 0, VX_PAGE_SIZE, HOLE, VX_MAP_READ | VX_MAP_WRITE, &at) == VX_OK);
}

// A fault retried, a stop, its reads and writes, and a fault resumed elsewhere.
static void check_debugged(void)
{
    struct handle memory = {}, domain = start("debugged", 3, true), thread = {}, stop = {};
    volatile uint64_t *word = hole_memory(&memory);
    VX_INCOMING(in);
    if (!fault(&in, 3, HOLE, &thread))
        return;
    word[0] = 5;
    fill(domain, memory);
    verdict(&in, VX_VERDICT_RETRY, 0);
    while (!word[1])
        vx_yield();

    EXPECT(vx_debug_stop(thread, &stop) == VX_OK);
    struct handle other = {};
    EXPECT(vx_debug_stop(thread, &other) == VX_BUSY);
    union {
        struct vx_regs_arm64 arm64;
        struct vx_regs_amd64 amd64;
    } regs;
    EXPECT(parked_regs(stop, &regs) == VX_OK);
#if defined(__aarch64__)
    EXPECT(regs.arm64.pc >= 0x40000000 && regs.arm64.sp < HOLE * 4);
#else
    EXPECT(regs.amd64.rip >= 0x40000000 && regs.amd64.rsp < HOLE * 4);
#endif
    uint64_t seen[2] = {}, again[2] = {};
    EXPECT(vx_debug_read(stop, HOLE, seen, 2) == VX_OK && seen[0] == 5 && seen[1]);
    for (uint64_t end = now() + 3 * MS; now() < end;)
        vx_yield();
    EXPECT(vx_debug_read(stop, HOLE, again, 2) == VX_OK && again[1] == seen[1]); // held
    EXPECT(vx_debug_read(stop, NOWHERE, seen, 1) == VX_INVALID);
    const uint64_t six = 6;
    EXPECT(vx_debug_write(stop, HOLE, &six, 1) == VX_OK);
    EXPECT(vx_close(&stop) == VX_OK);

    struct handle second = {};
    if (!fault(&in, 3, NOWHERE, &second))
        return;
    verdict(&in, VX_VERDICT_RESUME, (uintptr_t)resumed_here);
    ended(domain, 3, VX_CAUSE_EXIT, RESUMED);
    struct vx_thread_status info = {};
    EXPECT(vx_thread_info(thread, &info) == VX_OK && info.state == VX_THREAD_EXITED);
    EXPECT(vx_debug_stop(thread, &stop) == VX_REVOKED);
    EXPECT(vx_close(&second) == VX_OK);
    EXPECT(vx_close(&thread) == VX_OK);
    EXPECT(vx_close(&domain) == VX_OK);
    EXPECT(vx_unmap(vx_self(), (uintptr_t)word, VX_PAGE_SIZE) == VX_OK);
    EXPECT(vx_close(&memory) == VX_OK);
}

// A thread stopped while it runs, and sent elsewhere by its registers.
static void check_set_regs(void)
{
    struct handle memory = {}, domain = start("spins", 4, true), thread = {}, stop = {};
    volatile uint64_t *word = hole_memory(&memory);
    VX_INCOMING(in);
    if (!fault(&in, 4, HOLE + 8, &thread))
        return;
    fill(domain, memory);
    verdict(&in, VX_VERDICT_RETRY, 0);
    while (!word[1])
        vx_yield();
    EXPECT(vx_debug_stop(thread, &stop) == VX_OK);
#if defined(__aarch64__)
    struct vx_regs_arm64 regs = {};
    EXPECT(parked_regs(stop, &regs) == VX_OK);
    regs.pc = (uintptr_t)sent_here;
    regs.sp &= ~UINT64_C(15);
#else
    struct vx_regs_amd64 regs = {};
    EXPECT(parked_regs(stop, &regs) == VX_OK);
    regs.rip = (uintptr_t)sent_here;
    regs.rsp = (regs.rsp & ~UINT64_C(15)) - 8;
#endif
    EXPECT(vx_debug_set_regs(stop, &regs) == VX_OK);
    EXPECT(vx_close(&stop) == VX_OK);
    ended(domain, 4, VX_CAUSE_EXIT, DEBUGGED);
    EXPECT(vx_close(&thread) == VX_OK);
    EXPECT(vx_close(&domain) == VX_OK);
    EXPECT(vx_unmap(vx_self(), (uintptr_t)word, VX_PAGE_SIZE) == VX_OK);
    EXPECT(vx_close(&memory) == VX_OK);
}

// The other verdicts, a lost call, and a kill of a faulting child.
static void check_faults(void)
{
    VX_INCOMING(in);
    struct handle thread = {};

    struct handle domain = start("crashes", 5, true);
    if (!fault(&in, 5, NOWHERE, &thread))
        return;
    // Verdicts that are none: the token stays.
    const struct vx_msg unknown = {.tag = VX_VERDICT_END_DOMAIN + 1};
    EXPECT(vx_reply(&in.token, &unknown) == VX_INVALID && in.token.value);
    const struct vx_msg outside = {.tag = VX_VERDICT_RESUME, .words = 1, .word = {0}};
    EXPECT(vx_reply(&in.token, &outside) == VX_INVALID && in.token.value);
    const struct vx_msg carries = {.words = 1, .handles = 1, .word = {thread.value}};
    EXPECT(vx_reply(&in.token, &carries) == VX_INVALID && in.token.value);
    verdict(&in, VX_VERDICT_END_DOMAIN, 1234);
    ended(domain, 5, VX_CAUSE_FAULT, 1234);
    vx_close(&thread);
    vx_close(&domain);

    domain = start("crashes", 6, true);
    if (!fault(&in, 6, NOWHERE, &thread))
        return;
    verdict(&in, VX_VERDICT_END_THREAD, 0);
    ended(domain, 6, VX_CAUSE_EXIT, VX_END_FAULT | NOWHERE);
    vx_close(&thread);
    vx_close(&domain);

    domain = start("crashes", 7, true);
    if (!fault(&in, 7, NOWHERE, &thread))
        return;
    EXPECT(vx_token_drop(&in.token) == VX_OK);
    ended(domain, 7, VX_CAUSE_FAULT, VX_END_FAULT | NOWHERE);
    vx_close(&thread);
    vx_close(&domain);

    domain = start("crashes", 8, true);
    if (!fault(&in, 8, NOWHERE, &thread))
        return;
    EXPECT(vx_domain_kill(domain, 77) == VX_OK);
    ended(domain, 8, VX_CAUSE_KILLED, 77);
    // The call it died in is withdrawn.
    uint64_t token = in.token.value;
    VX_INCOMING(gone);
    EXPECT(vx_recv(faults, &gone, now() + NEVER_MS * MS, 0) == VX_OK);
    EXPECT(gone.msg.tag == VX_TAG_CALL_GONE && gone.msg.word[0] == token);
    const struct vx_msg retry = {.tag = VX_VERDICT_RETRY};
    EXPECT(vx_reply(&in.token, &retry) == VX_REVOKED);
    vx_close(&thread);
    vx_close(&domain);
}

int vx_main(void)
{
    const char *name = vx_arg(0);
    if (name && !is(name, "supervise-test"))
        return child(name);
    find_self();
    EXPECT(vx_endpoint_create(&faults) == VX_OK);
    EXPECT(vx_endpoint_create(&ends) == VX_OK);

    struct handle domain = start("exits", 1, false);
    ended(domain, 1, VX_CAUSE_EXIT, 7);
    vx_close(&domain);
    domain = start("crashes", 2, false);
    ended(domain, 2, VX_CAUSE_FAULT, VX_END_FAULT | NOWHERE);
    vx_close(&domain);

    check_debugged();
    check_set_regs();
    check_faults();
    return failures ? 1 : 0;
}
