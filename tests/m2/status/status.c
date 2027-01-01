// SPDX-License-Identifier: BSD-2-Clause
// Every status of M2's operations that a program can bring about and the other
// test programs do not (kernel invariant 7): each handle argument stale, of the
// wrong kind, ended and without its right; arguments refused; a full table; a
// spent budget, a handle table that cannot grow; bindings on the log and on pressure; the debugger.
// Exits 0 if all is well.
//
// The program launches itself again for what spends a domain.
#include <bootimg/bootimg.h>
#include <launch/launch.h>
#include <rt/string.h>
#include <stdatomic.h>
#include <urt/runtime.h>

#define MS UINT64_C(1000000)
// A deadline for what is bound to happen: a timer is armed, as the calls under
// test expect, but beyond the runner's own limit, which is the only watchdog.
// A slow machine ends no wait.
#define NEVER_MS UINT64_C(3600000)
#define PAGE ((uint64_t)VX_PAGE_SIZE)
#define RW (VX_MAP_READ | VX_MAP_WRITE)
#define BINDINGS_MAX 16 // M01-1 §6
#define DEBUG_WORDS 32
#define SOURCES_PER_SET 63
#define PEER_ENDPOINT ((enum vx_startup_type)100)

static _Atomic uint32_t failures;

#define EXPECT(cond)                                                                               \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            vx_print("status-test: line %d failed", __LINE__);                                     \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

#define EXPECT_STATUS(want, call)                                                                  \
    do {                                                                                           \
        enum vx_status got_ = (call);                                                              \
        if (got_ != (want)) {                                                                      \
            vx_print("status-test: line %d: %u, not %u", __LINE__, got_, (unsigned)(want));        \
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

static uint64_t late(void)
{
    return now() + NEVER_MS * MS;
}

static enum vx_status raw(uint32_t op, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3)
{
    return vx_status_of(vx_call((enum vx_op)op, a0, a1, a2, a3, 0, 0));
}

static struct handle weaker(struct handle h, uint32_t rights)
{
    struct handle out = {};
    EXPECT_STATUS(VX_OK, vx_duplicate(h, rights, &out));
    return out;
}

static struct handle without(struct handle h, uint32_t right)
{
    struct vx_info_result info = {};
    EXPECT_STATUS(VX_OK, vx_info(h, &info));
    return weaker(h, info.rights & ~right);
}

// A page of anonymous memory, mapped.
static uint64_t mapped(uint64_t pages, struct handle *memory)
{
    struct handle m = {};
    uint64_t at = 0;
    EXPECT_STATUS(VX_OK, vx_mem_create(pages, 0, 0, &m));
    EXPECT_STATUS(VX_OK, vx_map(vx_self(), m, 0, pages * PAGE, 0, RW, &at));
    if (memory)
        *memory = m;
    else
        vx_close(&m);
    return at;
}

static const struct vx_msg hello = {.words = 1, .word = {1}};

// A context for a thread that is never started.
static struct handle idle_sched(void)
{
    struct handle s = {};
    EXPECT_STATUS(VX_OK, vx_sched_create(VX_SCHED_TIMESHARE, 4, 2000, 0, 0, &s));
    return s;
}

static void never_runs(void) {}

// A thread of `domain`, created and not started.
static struct handle unstarted(struct handle domain, struct handle sched)
{
    static alignas(16) uint8_t stack[64];
    struct handle t = {};
    EXPECT_STATUS(VX_OK, vx_thread_create(domain, sched, (uintptr_t)never_runs,
                                          (uintptr_t)(stack + sizeof stack), 0, 0, &t, nullptr));
    return t;
}

// ---- every handle argument (M01-1 §3.3, steps 2 and 3) ----

struct arg {
    struct handle good;
    struct handle poor; // the same kind, without what the operation needs; 0: none
};

struct row {
    uint32_t op;
    struct arg arg[3];
};

static void check_row(const struct row *row, struct handle stale, struct handle ended,
                      struct handle other)
{
    for (unsigned i = 0; i < 3; i++) {
        if (!row->arg[i].good.value)
            continue;
        uint64_t a[3];
        for (unsigned k = 0; k < 3; k++)
            a[k] = row->arg[k].good.value;
        a[i] = stale.value;
        enum vx_status status = raw(row->op, a[0], a[1], a[2], 0);
        if (status != VX_BAD_HANDLE)
            vx_print("status-test: op %u arg %u stale: %u", row->op, i, status);
        EXPECT(status == VX_BAD_HANDLE);
        // An object that has ended, before its kind is looked at.
        a[i] = ended.value;
        status = raw(row->op, a[0], a[1], a[2], 0);
        if (status != VX_REVOKED)
            vx_print("status-test: op %u arg %u ended: %u", row->op, i, status);
        EXPECT(status == VX_REVOKED);
        if (row->op != VX_OP_destroy) { // which takes any kind
            a[i] = other.value;
            status = raw(row->op, a[0], a[1], a[2], 0);
            if (status != VX_BAD_HANDLE)
                vx_print("status-test: op %u arg %u wrong kind: %u", row->op, i, status);
            EXPECT(status == VX_BAD_HANDLE);
        }
        if (row->arg[i].poor.value) {
            a[i] = row->arg[i].poor.value;
            status = raw(row->op, a[0], a[1], a[2], 0);
            if (status != VX_NO_RIGHTS)
                vx_print("status-test: op %u arg %u no right: %u", row->op, i, status);
            EXPECT(status == VX_NO_RIGHTS);
        }
    }
}

static void check_handles(struct handle log)
{
    struct handle e = {}, pager = {}, paged = {}, plain = {}, signal = {}, counter = {}, set = {},
                  narrow_set = {}, badge = {}, bell = {}, domain = {}, pending = {}, stop = {};
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&e));
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&pager));
    EXPECT_STATUS(VX_OK, vx_mem_create_from(pager, 1, 4, VX_MEM_PAGED, 0, &paged));
    EXPECT_STATUS(VX_OK, vx_mem_create(1, 0, 0, &plain));
    EXPECT_STATUS(VX_OK, vx_signal_create(&signal));
    EXPECT_STATUS(VX_OK, vx_counter_create(0, &counter));
    EXPECT_STATUS(VX_OK, vx_waitset_create(&set));
    EXPECT_STATUS(VX_OK, vx_waitset_create(&narrow_set)); // no GRANT: no copy
    EXPECT_STATUS(VX_OK, vx_attenuate(narrow_set, VX_R_INSPECT));
    EXPECT_STATUS(VX_OK, vx_badge_create(e, 1, &badge));
    EXPECT_STATUS(VX_OK, vx_doorbell_create(signal, 1, 2, &bell));
    EXPECT_STATUS(VX_OK, vx_domain_create(0, 5, 32, &domain));
    struct handle sched = idle_sched(), thread = unstarted(domain, sched), other = idle_sched();
    EXPECT_STATUS(VX_OK, vx_call_start(e, &hello, 0, &pending));
    VX_INCOMING(in);
    EXPECT_STATUS(VX_OK, vx_recv(e, &in, 1, 0));
    EXPECT_STATUS(VX_OK, vx_debug_stop(thread, &stop));
    struct handle stale = weaker(signal, VX_R_GRANT), dead = stale;
    EXPECT_STATUS(VX_OK, vx_close(&dead));
    struct handle token = {in.token.value};
    struct handle ended = {}; // not on `e`: its notice would be received first
    EXPECT_STATUS(VX_OK, vx_badge_create(pager, 2, &ended));
    EXPECT_STATUS(VX_OK, vx_destroy(ended));

#define POOR(h, right) {(h), without((h), (right))}
#define ONLY(h)                                                                                    \
    {                                                                                              \
        (h), {}                                                                                    \
    }
#define NONE                                                                                       \
    {                                                                                              \
        {}, {}                                                                                     \
    }
    struct arg a_paged = POOR(paged, VX_R_MANAGE), a_source = POOR(plain, VX_R_MEMORY_MAP_READ);
    struct arg a_raise = POOR(signal, VX_R_SIGNAL_RAISE), a_wait = POOR(signal, VX_R_SIGNAL_WAIT);
    struct arg a_inspect = POOR(domain, VX_R_INSPECT), a_manage = POOR(domain, VX_R_MANAGE);
    struct arg a_reply = POOR(e, VX_R_ENDPOINT_REPLY), a_call = POOR(e, VX_R_ENDPOINT_CALL);
    struct arg a_badge = POOR(badge, VX_R_BADGE_CALL);
    struct arg a_set_manage = {set, narrow_set}, a_set_wait = {set, narrow_set};
    struct arg a_log = POOR(log, VX_R_MEMORY_MAP_READ);
    const struct row rows[] = {
        {VX_OP_mem_supply, {a_paged, NONE, a_source}},
        {VX_OP_mem_dirty, {a_paged, NONE, NONE}},
        {VX_OP_mem_evict, {a_paged, NONE, NONE}},
        {VX_OP_mem_fail, {a_paged, NONE, NONE}},
        {VX_OP_pressure_bind, {NONE, a_raise, NONE}},
        {VX_OP_domain_info, {a_inspect, NONE, NONE}},
        {VX_OP_fault_bind, {a_manage, a_reply, NONE}},
        {VX_OP_domain_watch, {a_inspect, a_reply, NONE}},
        {VX_OP_signal_raise, {a_raise, NONE, NONE}},
        {VX_OP_signal_wait, {a_wait, NONE, NONE}},
        {VX_OP_doorbell_create, {POOR(signal, VX_R_MANAGE), NONE, NONE}},
        {VX_OP_doorbell_ring, {POOR(bell, VX_R_DOORBELL_RING), NONE, NONE}},
        {VX_OP_counter_signal, {POOR(counter, VX_R_COUNTER_SIGNAL), NONE, NONE}},
        {VX_OP_counter_wait, {POOR(counter, VX_R_COUNTER_WAIT), NONE, NONE}},
        {VX_OP_counter_page, {POOR(counter, VX_R_COUNTER_WAIT), NONE, NONE}},
        {VX_OP_waitset_watch, {a_set_manage, a_wait, NONE}},
        {VX_OP_waitset_watch, {a_set_manage, POOR(counter, VX_R_COUNTER_WAIT), NONE}},
        {VX_OP_waitset_watch, {a_set_manage, a_reply, NONE}},
        {VX_OP_waitset_watch, {a_set_manage, a_inspect, NONE}},
        {VX_OP_waitset_watch, {a_set_manage, POOR(thread, VX_R_INSPECT), NONE}},
        {VX_OP_waitset_wait, {a_set_wait, NONE, NONE}},
        {VX_OP_badge_create, {a_reply, NONE, NONE}},
        {VX_OP_call, {a_call, NONE, NONE}},
        {VX_OP_call, {a_badge, NONE, NONE}},
        {VX_OP_call_start, {a_call, NONE, NONE}},
        {VX_OP_call_start, {a_badge, NONE, NONE}},
        {VX_OP_call_result, {ONLY(pending), NONE, NONE}},
        {VX_OP_call_cancel, {ONLY(pending), NONE, NONE}},
        {VX_OP_recv, {a_reply, NONE, NONE}},
        {VX_OP_reply, {ONLY(token), NONE, NONE}},
        {VX_OP_reply_recv, {ONLY(token), NONE, a_reply}},
        {VX_OP_thread_cancel, {POOR(thread, VX_R_MANAGE), NONE, NONE}},
        {VX_OP_log_watch, {a_log, a_raise, NONE}},
        {VX_OP_debug_stop, {POOR(thread, VX_R_DEBUG), NONE, NONE}},
        {VX_OP_debug_get_regs, {ONLY(stop), NONE, NONE}},
        {VX_OP_debug_set_regs, {ONLY(stop), NONE, NONE}},
        {VX_OP_debug_read, {ONLY(stop), NONE, NONE}},
        {VX_OP_debug_write, {ONLY(stop), NONE, NONE}},
        {VX_OP_destroy, {POOR(badge, VX_R_DESTROY), NONE, NONE}},
    };
    for (unsigned i = 0; i < sizeof rows / sizeof *rows; i++)
        check_row(&rows[i], stale, ended, other);
    // A lease is the one thing pressure_bind's first argument may be: none yet.
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_pressure_bind, stale.value, signal.value, 1, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_pressure_bind, signal.value, signal.value, 1, 0));
    EXPECT_STATUS(VX_REVOKED, raw(VX_OP_pressure_bind, ended.value, signal.value, 1, 0));
    EXPECT_STATUS(VX_OK, vx_close(&ended));

    EXPECT_STATUS(VX_OK, vx_reply(&in.token, &hello));
    EXPECT_STATUS(VX_OK, vx_close(&stop));
    EXPECT_STATUS(VX_OK, vx_domain_kill(domain, 1));
    struct handle *all[] = {&e,     &pager, &paged, &plain,  &signal, &counter, &set,   &narrow_set,
                            &badge, &bell,  &sched, &thread, &other,  &pending, &domain};
    for (unsigned i = 0; i < sizeof all / sizeof *all; i++)
        EXPECT_STATUS(VX_OK, vx_close(all[i]));
}

// ---- numbers and arguments ----

static void check_numbers(void)
{
    EXPECT_STATUS(VX_INVALID, raw(0, 0, 0, 0, 0));
    EXPECT_STATUS(VX_INVALID, raw(VX_OP_END, 0, 0, 0, 0));
    EXPECT_STATUS(VX_INVALID, raw(VX_OP_END + 100, 0, 0, 0, 0));
    for (uint32_t op = VX_OP_trace_rings; op <= VX_OP_trace_mask; op++)
        EXPECT_STATUS(VX_BAD_HANDLE, raw(op, 0, 0, 0, 0));
    for (uint32_t op = VX_OP_platform_framebuffer; op < VX_OP_trap_create; op++)
        EXPECT_STATUS(VX_UNSUPPORTED, raw(op, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_trap_create, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_trap_call, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_quiesce_register, 0, 0, 0, 0));
    for (uint32_t op = VX_OP_stream_create; op <= VX_OP_stream_faults; op++)
        EXPECT_STATUS(VX_BAD_HANDLE, raw(op, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_stream_exclude, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_line_message, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_ports_grant, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_line_wired, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_line_ack, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_line_info, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_line_steer, 0, 0, 0, 0));
    // The hardware is the device manager's: this program has no authority for it.
    EXPECT_STATUS(VX_NO_RIGHTS, raw(VX_OP_lease_root, 0, 0, 0, 0));
    for (uint32_t op = VX_OP_lease_derive; op <= VX_OP_lease_notify; op++)
        EXPECT_STATUS(VX_BAD_HANDLE, raw(op, 0, 0, 0, 0));
    EXPECT_STATUS(VX_BAD_HANDLE, raw(VX_OP_window_create, 0, 0, 0, 0));
    // The supervisor's heartbeat is not this program's to send.
    EXPECT_STATUS(VX_NO_RIGHTS, vx_heartbeat());
}

static void check_pager_arguments(void)
{
    struct handle pager = {}, paged = {}, source = {}, uncached = {};
    uint64_t done = 0, bits[8];
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&pager));
    EXPECT_STATUS(VX_OK, vx_mem_create_from(pager, 1, 8, VX_MEM_PAGED, 0, &paged));
    EXPECT_STATUS(VX_OK, vx_mem_create(2, 0, 0, &source));
    EXPECT_STATUS(VX_OK, vx_mem_create(2, VX_MEM_UNCACHED, 0, &uncached));
    EXPECT_STATUS(VX_INVALID, vx_mem_supply(paged, 1, source, 0, 1, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_supply(paged, 0, source, 1, 1, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_supply(paged, 0, source, 0, 0, &done));
    EXPECT_STATUS(VX_LIMIT, vx_mem_supply(paged, 0, source, 0, VX_PAGES_PER_CALL + 1, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_supply(paged, 0, uncached, 0, 1, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_supply(paged, 0, source, PAGE, 2, &done)); // past the source
    EXPECT_STATUS(VX_INVALID, vx_mem_supply(paged, 7 * PAGE, source, 0, 2, &done));
    EXPECT_STATUS(VX_OK, vx_mem_supply(paged, 0, source, 0, 2, &done));
    EXPECT(done == 2);
    EXPECT_STATUS(VX_INVALID, vx_mem_dirty(paged, 1, 1, bits, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_dirty(paged, 0, 0, bits, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_dirty(paged, 0, 9, bits, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_dirty(paged, 0, 1, (uint64_t *)16, &done));
    EXPECT_STATUS(VX_INVALID,
                  vx_mem_dirty(paged, 0, 1, (uint64_t *)(uintptr_t)((char *)bits + 4), &done));
    EXPECT_STATUS(VX_LIMIT, vx_mem_dirty(paged, 0, VX_PAGES_PER_CALL + 1, bits, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_evict(paged, 1, 1, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_evict(paged, 0, 0, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_evict(paged, 8 * PAGE, 1, &done));
    EXPECT_STATUS(VX_LIMIT, vx_mem_evict(paged, 0, VX_PAGES_PER_CALL + 1, &done));
    EXPECT_STATUS(VX_INVALID, vx_mem_fail(paged, 1, 1));
    EXPECT_STATUS(VX_INVALID, vx_mem_fail(paged, 0, 0));
    EXPECT_STATUS(VX_INVALID, vx_mem_fail(paged, 8 * PAGE, 1));
    EXPECT_STATUS(VX_LIMIT, vx_mem_fail(paged, 0, VX_PAGES_PER_CALL + 1));
    vx_close(&paged);
    vx_close(&pager);
    vx_close(&source);
    vx_close(&uncached);
}

static void check_call_arguments(void)
{
    struct handle e = {}, signal = {}, pending = {}, other = {};
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&e));
    EXPECT_STATUS(VX_OK, vx_signal_create(&signal));
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&other));
    struct handle ended = weaker(other, VX_R_GRANT | VX_R_ENDPOINT_CALL);
    EXPECT_STATUS(VX_OK, vx_close(&other)); // its last REPLY
    struct handle ungranted = weaker(signal, VX_R_SIGNAL_RAISE);
    alignas(8) static uint8_t bytes[sizeof(struct vx_msg) + 8];
    memcpy(bytes + 4, &hello, sizeof hello);
    struct vx_msg reply;
    const struct vx_msg over = {.words = 33}, crowd = {.words = 4, .handles = 4},
                        more = {.words = 1, .handles = 2}, none = {.words = 1, .handles = 1},
                        kept = {.words = 1, .handles = 1, .word = {ungranted.value}},
                        gone = {.words = 1, .handles = 1, .word = {ended.value}};
    const struct vx_msg *unaligned = (const void *)(bytes + 4);
    const struct {
        const struct vx_msg *m;
        enum vx_status status;
    } bad[] = {
        {unaligned, VX_INVALID}, {(const void *)16, VX_INVALID},
        {&over, VX_INVALID},     {&crowd, VX_INVALID},
        {&more, VX_INVALID},     {&none, VX_BAD_HANDLE},
        {&kept, VX_NO_RIGHTS},   {&gone, VX_REVOKED},
    };
    EXPECT_STATUS(VX_OK, vx_call_start(e, &hello, 0, &pending));
    VX_INCOMING(in);
    EXPECT_STATUS(VX_OK, vx_recv(e, &in, 1, 0));
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) {
        struct handle p = {};
        EXPECT_STATUS(bad[i].status, vx_ipc_call(e, bad[i].m, &reply, 0, 0));
        EXPECT_STATUS(bad[i].status, vx_call_start(e, bad[i].m, 0, &p));
        EXPECT_STATUS(bad[i].status, vx_reply(&in.token, bad[i].m));
        EXPECT(in.token.value);
        EXPECT_STATUS(bad[i].status, vx_reply_recv(&in.token, bad[i].m, e, &in, 1, 0));
        EXPECT(in.token.value);
    }
    EXPECT_STATUS(VX_INVALID, vx_ipc_call(e, &hello, (struct vx_msg *)(bytes + 4), 0, 0));
    // Raw: the wrapper would look at what is there.
    EXPECT_STATUS(VX_INVALID, raw(VX_OP_reply_recv, in.token.value, VX_PTR(&hello), e.value,
                                  VX_PTR(bytes + 4)));
    EXPECT_STATUS(VX_INVALID, raw(VX_OP_reply_recv, in.token.value, VX_PTR(&hello), e.value, 16));
    EXPECT(in.token.value); // nothing was replied
    EXPECT_STATUS(VX_INVALID, raw(VX_OP_recv, e.value, 16, 1, 0));
    // The receive half's statuses, the reply given each time.
    EXPECT_STATUS(VX_WOULD_BLOCK, vx_reply_recv(&in.token, &hello, e, &in, 1, 0));
    EXPECT(!in.token.value);
    EXPECT_STATUS(VX_INVALID, vx_call_result(pending, (struct vx_msg *)(bytes + 4)));
    EXPECT_STATUS(VX_INVALID, vx_call_result(pending, (struct vx_msg *)16));
    EXPECT_STATUS(VX_OK, vx_call_result(pending, &reply));
    EXPECT_STATUS(VX_OK, vx_close(&pending));
    EXPECT_STATUS(VX_OK, vx_call_start(e, &hello, 0, &pending));
    EXPECT_STATUS(VX_OK, vx_recv(e, &in, 1, 0));
    EXPECT_STATUS(VX_TIMED_OUT, vx_reply_recv(&in.token, &hello, e, &in, now() + MS, 0));
    EXPECT_STATUS(VX_OK, vx_close(&pending));
    // A call whose deadline passes, taken and not. A machine can be slow enough
    // that it passes before the receive: the call is then the untaken kind,
    // which is right too. The taken one's rules are test_ipc's, on its own clock.
    uint64_t deadline = now() + 2 * MS;
    EXPECT_STATUS(VX_OK, vx_call_start(e, &hello, deadline, &pending));
    enum vx_status taken = vx_recv(e, &in, 1, 0);
    EXPECT(taken == VX_OK || (taken == VX_WOULD_BLOCK && now() >= deadline));
    while (now() <= deadline)
        vx_yield();
    EXPECT_STATUS(VX_TIMED_OUT, vx_call_result(pending, &reply));
    if (taken == VX_OK) {
        EXPECT_STATUS(VX_REVOKED, vx_reply(&in.token, &hello));
        EXPECT(!in.token.value);
    }
    EXPECT_STATUS(VX_OK, vx_recv(e, &in, 1, 0)); // call gone
    EXPECT_STATUS(VX_OK, vx_close(&pending));
    struct handle thread = idle_sched(); // any handle: flags are checked after it
    EXPECT_STATUS(VX_BAD_HANDLE, vx_thread_cancel(thread, 2));
    vx_close(&thread);
    vx_close(&ended);
    vx_close(&ungranted);
    vx_close(&signal);
    vx_close(&e);
}

// ---- the log and pressure ----

static void check_log_and_random(struct handle log)
{
    char text[VX_LOG_TEXT + 1] = {};
    EXPECT_STATUS(VX_INVALID, vx_status_of(VX_SYS(log_write, 256, VX_PTR(text), 1, 0, 0, 0)));
    EXPECT_STATUS(VX_INVALID, vx_log_write(1, text, sizeof text));
    EXPECT_STATUS(VX_INVALID, vx_log_write(1, (const char *)16, 4));
    uint8_t bytes[VX_RANDOM_MAX + 1] = {};
    EXPECT_STATUS(VX_INVALID, vx_random_read(bytes, sizeof bytes));
    EXPECT_STATUS(VX_INVALID, vx_random_read((void *)16, 4));
    EXPECT_STATUS(VX_OK, vx_random_read(bytes, 0));
    EXPECT_STATUS(VX_OK, vx_random_read(bytes, VX_RANDOM_MAX));

    struct handle memory = {}, s[BINDINGS_MAX + 1];
    uint64_t got = 0;
    EXPECT_STATUS(VX_OK, vx_mem_create(1, 0, 0, &memory));
    for (unsigned i = 0; i <= BINDINGS_MAX; i++)
        EXPECT_STATUS(VX_OK, vx_signal_create(&s[i]));
    EXPECT_STATUS(VX_INVALID, vx_log_watch(memory, s[0], 1));
    for (unsigned i = 0; i < BINDINGS_MAX; i++)
        EXPECT_STATUS(VX_OK, vx_log_watch(log, s[i], 4));
    EXPECT_STATUS(VX_LIMIT, vx_log_watch(log, s[BINDINGS_MAX], 4));
    EXPECT_STATUS(VX_OK, vx_log_watch(log, s[0], 2)); // one binding a signal
    vx_print("status-test: a line for the log's watchers");
    EXPECT_STATUS(VX_OK, vx_signal_wait(s[0], 6, late(), 0, &got));
    EXPECT(got == 2);
    EXPECT_STATUS(VX_OK, vx_signal_wait(s[BINDINGS_MAX - 1], 6, late(), 0, &got));
    EXPECT(got == 4);
    for (unsigned i = 0; i < BINDINGS_MAX; i++)
        EXPECT_STATUS(VX_OK, vx_log_watch(log, s[i], 0));
    // What was owed is raised from a queue. A witness that watches a line of its
    // own has been raised once the queue has gone past it.
    EXPECT_STATUS(VX_OK, vx_log_watch(log, s[BINDINGS_MAX], 1));
    vx_print("status-test: a line for the witness");
    EXPECT_STATUS(VX_OK, vx_signal_wait(s[BINDINGS_MAX], 1, late(), 0, &got));
    (void)vx_signal_wait(s[0], ~0ull, 1, 0, &got);
    vx_print("status-test: and one they do not see");
    EXPECT_STATUS(VX_OK, vx_signal_wait(s[BINDINGS_MAX], 1, late(), 0, &got));
    EXPECT_STATUS(VX_WOULD_BLOCK, vx_signal_wait(s[0], ~0ull, 1, 0, &got));
    EXPECT_STATUS(VX_OK, vx_log_watch(log, s[BINDINGS_MAX], 0));
    for (unsigned i = 0; i <= BINDINGS_MAX; i++)
        vx_close(&s[i]);
    vx_close(&memory);
}

static void check_pressure(void)
{
    struct handle none = {}, s[BINDINGS_MAX + 1], eager = {};
    uint64_t got = 0;
    for (unsigned i = 0; i <= BINDINGS_MAX; i++)
        EXPECT_STATUS(VX_OK, vx_signal_create(&s[i]));
    struct vx_domain_status d = {};
    EXPECT_STATUS(VX_OK, vx_domain_info(vx_self(), &d));
    uint64_t free = 8192 - d.pages; // the budget userboot gives a test
    EXPECT_STATUS(VX_OK, vx_pressure_bind(none, s[0], 8, free - 256));
    EXPECT_STATUS(VX_TIMED_OUT, vx_signal_wait(s[0], 8, now() + 5 * MS, 0, &got));
    EXPECT_STATUS(VX_OK, vx_mem_create(512, VX_MEM_EAGER, 0, &eager));
    EXPECT_STATUS(VX_OK, vx_signal_wait(s[0], 8, late(), 0, &got));
    EXPECT_STATUS(VX_OK, vx_close(&eager));
    // Already short: raised at once.
    EXPECT_STATUS(VX_OK, vx_pressure_bind(none, s[1], 1, UINT64_MAX));
    EXPECT_STATUS(VX_OK, vx_signal_wait(s[1], 1, late(), 0, &got));
    for (unsigned i = 2; i < BINDINGS_MAX; i++)
        EXPECT_STATUS(VX_OK, vx_pressure_bind(none, s[i], 1, 0));
    EXPECT_STATUS(VX_LIMIT, vx_pressure_bind(none, s[BINDINGS_MAX], 1, 0));
    for (unsigned i = 0; i < BINDINGS_MAX; i++)
        EXPECT_STATUS(VX_OK, vx_pressure_bind(none, s[i], 0, 0));
    EXPECT_STATUS(VX_OK, vx_pressure_bind(none, s[BINDINGS_MAX], 1, 0));
    EXPECT_STATUS(VX_OK, vx_pressure_bind(none, s[BINDINGS_MAX], 0, 0));
    for (unsigned i = 0; i <= BINDINGS_MAX; i++)
        vx_close(&s[i]);
}

// ---- the debugger ----

static int sleeps_on(void *arg)
{
    uint64_t got;
    vx_signal_wait(*(struct handle *)arg, 1, late(), 0, &got);
    return 0;
}

static _Atomic uint64_t spins;
static _Atomic bool stop_spinning;

static int spin(void *arg)
{
    (void)arg;
    while (!stop_spinning)
        spins++;
    return 0;
}

// The debugger reaches the target's present pages only, and asks no pager for
// one (M01-3 §4.3). `domain` is the stopped thread's, not this one.
static void check_debug_paged(struct handle domain, struct handle stop)
{
    struct handle pager = {}, paged = {}, source = {};
    uint64_t at = 0, done = 0, words[1] = {7};
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&pager));
    EXPECT_STATUS(VX_OK, vx_mem_create_from(pager, 1, 2, VX_MEM_PAGED, 0, &paged));
    EXPECT_STATUS(VX_OK, vx_mem_create(1, VX_MEM_EAGER, 0, &source));
    EXPECT_STATUS(VX_OK, vx_map(domain, paged, 0, 2 * PAGE, 0, RW, &at));
    // Not yet supplied.
    EXPECT_STATUS(VX_INVALID, vx_debug_read(stop, at, words, 1));
    EXPECT_STATUS(VX_INVALID, vx_debug_write(stop, at, words, 1));
    VX_INCOMING(in);
    EXPECT_STATUS(VX_WOULD_BLOCK, vx_recv(pager, &in, 1, 0)); // no page was wanted
    EXPECT_STATUS(VX_OK, vx_mem_supply(paged, 0, source, 0, 1, &done));
    EXPECT_STATUS(VX_OK, vx_debug_write(stop, at, words, 1));
    words[0] = 0;
    EXPECT_STATUS(VX_OK, vx_debug_read(stop, at, words, 1));
    EXPECT(words[0] == 7);
    // Failed.
    EXPECT_STATUS(VX_OK, vx_mem_fail(paged, PAGE, 1));
    EXPECT_STATUS(VX_INVALID, vx_debug_read(stop, at + PAGE, words, 1));
    EXPECT_STATUS(VX_INVALID, vx_debug_write(stop, at + PAGE, words, 1));
    vx_close(&source);
    vx_close(&paged);
    vx_close(&pager);
}

static void check_debug(void)
{
    struct handle signal = {}, stop = {}, second = {};
    EXPECT_STATUS(VX_OK, vx_signal_create(&signal));
    struct vx_thread t;
    EXPECT_STATUS(VX_OK, vx_thread_spawn(&t, sleeps_on, &signal, nullptr));
    struct vx_thread_status info = {};
    while (vx_thread_info(t.handle, &info) == VX_OK && info.state != VX_THREAD_BLOCKED)
        vx_yield();
    EXPECT_STATUS(VX_OK, vx_debug_stop(t.handle, &stop));
    EXPECT_STATUS(VX_BUSY, vx_debug_stop(t.handle, &second));
    alignas(8) uint8_t regs[sizeof(struct vx_regs_arm64) + sizeof(struct vx_regs_amd64)] = {};
    uint64_t words[DEBUG_WORDS + 1] = {}, local = 5;
    EXPECT_STATUS(VX_OK, vx_debug_get_regs(stop, regs));   // asleep is parked
    EXPECT_STATUS(VX_BUSY, vx_debug_set_regs(stop, regs)); // but its wait may write them
    EXPECT_STATUS(VX_INVALID, vx_debug_get_regs(stop, regs + 4));
    EXPECT_STATUS(VX_INVALID, vx_debug_get_regs(stop, (void *)16));
    EXPECT_STATUS(VX_INVALID, vx_debug_set_regs(stop, regs + 4));
    EXPECT_STATUS(VX_INVALID, vx_debug_set_regs(stop, (void *)16));
    uint64_t text = (uintptr_t)spin & ~UINT64_C(7);
    EXPECT_STATUS(VX_OK, vx_debug_read(stop, text, words, 1));
    EXPECT_STATUS(VX_INVALID, vx_debug_read(stop, text, words, DEBUG_WORDS + 1));
    EXPECT_STATUS(VX_INVALID, vx_debug_read(stop, 16, words, 1));
    EXPECT_STATUS(VX_INVALID, vx_debug_read(stop, text, (uint64_t *)16, 1));
    EXPECT_STATUS(VX_INVALID, vx_debug_write(stop, text, words, 1)); // code
    EXPECT_STATUS(VX_INVALID, vx_debug_write(stop, (uintptr_t)&local, (uint64_t *)16, 1));
    EXPECT_STATUS(VX_INVALID, vx_debug_write(stop, (uintptr_t)&local, words, DEBUG_WORDS + 1));
    EXPECT_STATUS(VX_OK, vx_debug_write(stop, (uintptr_t)&local, words, 1));
    EXPECT(*(volatile uint64_t *)&local == words[0]);
    EXPECT_STATUS(VX_OK, vx_close(&stop));
    EXPECT_STATUS(VX_INVALID, vx_thread_cancel(t.handle, 2));
    EXPECT_STATUS(VX_OK, vx_signal_raise(signal, 1));
    EXPECT(vx_thread_join(&t) == 0);
    vx_close(&signal);

    // A thread that runs on another core is not parked at once. On one core it
    // is never running while this one is, and so is always parked.
    const volatile struct vx_support *support = (const void *)VX_SUPPORT_PAGE;
    EXPECT_STATUS(VX_OK, vx_thread_spawn(&t, spin, nullptr, nullptr));
    bool busy = false;
    for (unsigned i = 0; i < 2000 && !busy; i++) {
        for (uint64_t seen = spins; spins == seen;) {
        }
        EXPECT_STATUS(VX_OK, vx_debug_stop(t.handle, &stop));
        enum vx_status status = vx_debug_get_regs(stop, regs);
        EXPECT(status == VX_OK || status == VX_BUSY);
        busy = status == VX_BUSY;
        EXPECT_STATUS(VX_OK, vx_close(&stop));
    }
    EXPECT(busy == (support->cores >= 2));
    stop_spinning = true;
    EXPECT(vx_thread_join(&t) == 0);

    // One that has exited.
    struct handle domain = {};
    EXPECT_STATUS(VX_OK, vx_domain_create(0, 5, 32, &domain));
    struct handle sched = idle_sched(), thread = unstarted(domain, sched);
    EXPECT_STATUS(VX_OK, vx_debug_stop(thread, &stop));
    check_debug_paged(domain, stop);
    EXPECT_STATUS(VX_OK, vx_domain_kill(domain, 3));
    struct vx_domain_status dead = {};
    EXPECT_STATUS(VX_OK, vx_wait_dead(domain, late(), &dead));
    EXPECT_STATUS(VX_REVOKED, vx_debug_get_regs(stop, regs));
    EXPECT_STATUS(VX_REVOKED, vx_debug_set_regs(stop, regs));
    EXPECT_STATUS(VX_REVOKED, vx_debug_read(stop, text, words, 1));
    EXPECT_STATUS(VX_REVOKED, vx_debug_write(stop, (uintptr_t)&local, words, 1));
    EXPECT_STATUS(VX_REVOKED, vx_debug_stop(thread, &second));
    // A domain already dead is told at once, and an unbinding is no error.
    struct handle ends = {};
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&ends));
    EXPECT_STATUS(VX_OK, vx_domain_watch(domain, ends, 9));
    VX_INCOMING(in);
    EXPECT_STATUS(VX_OK, vx_recv(ends, &in, 1, 0));
    EXPECT(in.msg.tag == VX_TAG_DOMAIN_GONE && in.cookie == 9 && in.msg.word[2] == 3);
    EXPECT_STATUS(VX_OK, vx_fault_bind(domain, ends, 1));
    EXPECT_STATUS(VX_OK, vx_fault_bind(domain, (struct handle){}, 0));
    vx_close(&ends);
    vx_close(&stop);
    vx_close(&thread);
    vx_close(&sched);
    vx_close(&domain);
}

// ---- in domains of their own ----

static const void *self_elf;
static size_t self_size;

static void find_self(void)
{
    struct handle image = vx_startup_handle(VX_START_BOOT_IMAGE);
    struct vx_info_result info;
    EXPECT_STATUS(VX_OK, vx_info(image, &info));
    uint64_t at = 0;
    EXPECT_STATUS(VX_OK, vx_map(vx_self(), image, 0, info.a * PAGE, 0, VX_MAP_READ, &at));
    struct bootimg_entry entry;
    EXPECT(bootimg_find((const void *)(uintptr_t)at, info.a * PAGE, "status-test", &entry));
    self_elf = entry.data;
    self_size = entry.size;
}

static struct handle start(const char *name, uint32_t authorities, uint64_t pages,
                           const struct vx_grant_spec *grant)
{
    const struct vx_program program = {.elf = self_elf,
                                       .elf_size = self_size,
                                       .name = name,
                                       .authorities = authorities,
                                       .max_priority = 32,
                                       .budget_pages = pages,
                                       .grants = grant,
                                       .grant_count = grant ? 1 : 0};
    struct handle domain = {};
    const char *why = "";
    enum vx_status status = vx_launch(vx_self(), &program, &domain, &why);
    if (status != VX_OK)
        vx_print("status-test: launch: %s answered %u", why, status);
    EXPECT(status == VX_OK);
    return domain;
}

static void ends_well(struct handle domain, int line)
{
    struct vx_domain_status s = {};
    EXPECT_STATUS(VX_OK, vx_wait_dead(domain, late(), &s));
    if (s.code)
        vx_print("status-test: a child ended with %llx", (unsigned long long)s.code);
    if (s.cause != VX_CAUSE_EXIT || s.code)
        vx_print("status-test: child of line %d, cause %u", line, s.cause);
    EXPECT(s.cause == VX_CAUSE_EXIT && s.code == 0);
    vx_close(&domain);
}

// Without the LOG authority: it exits with the line that failed.
static int nolog(void)
{
    return vx_log_write(1, "x", 1) == VX_NO_RIGHTS ? 0 : __LINE__;
}

// Replies to everything with a handle.
static int server(void)
{
    struct handle e = vx_startup_handle(PEER_ENDPOINT);
    VX_INCOMING(in);
    for (;;) {
        if (vx_recv(e, &in, late(), 0) != VX_OK)
            return 1;
        if (!in.token.value)
            continue;
        const struct vx_msg m = {.words = 1, .handles = 1, .word = {vx_self().value}};
        if (vx_reply(&in.token, &m) != VX_OK)
            return 2;
        if (in.msg.word[0] == 0)
            return 0;
    }
}

// Answers one call and sleeps in the receive half of reply_recv: what that
// half says is its exit code.
static int replies_then_receives(void *arg)
{
    struct handle e = *(struct handle *)arg;
    VX_INCOMING(in);
    if (vx_recv(e, &in, late(), 0) != VX_OK)
        return -1;
    return (int)vx_reply_recv(&in.token, &hello, e, &in, late(), 0);
}

// The thread is asleep there when this returns. Its own token's slot is what it
// would receive into, so only another thread can take that, while it sleeps.
static void start_receiver(struct vx_thread *t, struct handle *e)
{
    struct handle first = {};
    struct vx_msg reply;
    EXPECT_STATUS(VX_OK, vx_call_start(*e, &hello, 0, &first));
    EXPECT_STATUS(VX_OK, vx_thread_spawn(t, replies_then_receives, e, nullptr));
    while (vx_call_result(first, &reply) == VX_WOULD_BLOCK)
        vx_yield();
    struct vx_thread_status info = {};
    while (vx_thread_info(t->handle, &info) == VX_OK && info.state != VX_THREAD_BLOCKED)
        vx_yield();
    vx_close(&first);
}

// The full table. What a receive and a call_result do with it is ipc-test's.
static void check_full_table(void)
{
    static struct handle all[VX_HANDLES_MAX];
    struct handle e = {}, peer = {}, signal = {}, counter = {}, domain = {}, p = {};
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&e));
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&peer));
    EXPECT_STATUS(VX_OK, vx_signal_create(&signal));
    EXPECT_STATUS(VX_OK, vx_counter_create(0, &counter));
    EXPECT_STATUS(VX_OK, vx_domain_create(0, 5, 32, &domain));
    struct handle sched = idle_sched(), spare = idle_sched(), thread = unstarted(domain, sched);
    const struct vx_grant_spec grant = {PEER_ENDPOINT, peer, VX_R_ENDPOINT_REPLY};
    struct handle serving = start("server", VX_AUTH_LOG, 512, &grant);
    struct handle listening = {}, last = {};
    struct vx_thread receiver;
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&listening));
    start_receiver(&receiver, &listening);
    unsigned n = 0;
    enum vx_status status = VX_OK;
    while (n < VX_HANDLES_MAX && (status = vx_duplicate(signal, VX_R_GRANT, &all[n])) == VX_OK)
        n++;
    EXPECT(status == VX_LIMIT);
    EXPECT_STATUS(VX_LIMIT, vx_endpoint_create(&p));
    EXPECT_STATUS(VX_LIMIT, vx_badge_create(e, 1, &p));
    EXPECT_STATUS(VX_LIMIT, vx_signal_create(&p));
    EXPECT_STATUS(VX_LIMIT, vx_doorbell_create(signal, 1, 2, &p));
    EXPECT_STATUS(VX_LIMIT, vx_counter_create(0, &p));
    EXPECT_STATUS(VX_LIMIT, vx_counter_page(counter, &p));
    EXPECT_STATUS(VX_LIMIT, vx_waitset_create(&p));
    EXPECT_STATUS(VX_LIMIT, vx_debug_stop(thread, &p));
    EXPECT_STATUS(VX_LIMIT, vx_call_start(e, &hello, 0, &p));
    // A reply's handle finds no slot: the call's status says so.
    struct vx_msg m = {.words = 1, .word = {0}}, reply;
    EXPECT_STATUS(VX_LIMIT, vx_ipc_call(peer, &m, &reply, late(), 0));
    // The receive half of reply_recv finds none either: the call that wakes the
    // receiver has taken the last.
    EXPECT_STATUS(VX_OK, vx_close(&all[--n]));
    EXPECT_STATUS(VX_OK, vx_call_start(listening, &hello, 0, &last));
    EXPECT(vx_thread_join(&receiver) == VX_LIMIT);
    vx_close(&last);
    vx_close(&listening);
    while (n)
        EXPECT_STATUS(VX_OK, vx_close(&all[--n]));
    ends_well(serving, __LINE__);
    vx_close(&e);
    vx_close(&peer);
    vx_close(&signal);
    vx_close(&counter);
    vx_close(&thread);
    vx_close(&sched);
    vx_close(&spare);
    vx_close(&domain);
}

// Makes one of each until the budget refuses: nothing is kept track of, the
// domain's end frees it all.
enum maker {
    MAKE_MEMORY,
    MAKE_ENDPOINT,
    MAKE_COUNTER,
    MAKE_WAITSET,
    MAKE_DOMAIN,
    MAKE_SIGNAL,
    MAKE_BADGE,
    MAKE_DOORBELL,
    MAKERS
};

static enum vx_status make(enum maker what, struct handle e, struct handle signal)
{
    struct handle h = {};
    switch (what) {
    case MAKE_MEMORY:
        return vx_mem_create(1, VX_MEM_EAGER, 0, &h);
    case MAKE_ENDPOINT:
        return vx_endpoint_create(&h);
    case MAKE_COUNTER:
        return vx_counter_create(0, &h);
    case MAKE_WAITSET:
        return vx_waitset_create(&h);
    case MAKE_DOMAIN:
        return vx_domain_create(0, 5, 0, &h);
    case MAKE_SIGNAL:
        return vx_signal_create(&h);
    case MAKE_BADGE:
        return vx_badge_create(e, 1, &h);
    default:
        return vx_doorbell_create(signal, 1, 2, &h);
    }
}

// The first refusal.
static enum vx_status drain(enum maker what, struct handle e, struct handle signal)
{
    enum vx_status status;
    while ((status = make(what, e, signal)) == VX_OK) {
    }
    return status;
}

// What the calls after this one use of the stack, paid for while there is
// budget.
[[gnu::noinline]] static void touch_stack(void)
{
    volatile uint8_t deep[32 * 1024];
    for (size_t i = 0; i < sizeof deep; i += PAGE)
        deep[i] = 1;
}

// Lets this core run what it has queued. Each sleep ends in a timer tick here,
// and a tick with reclaim queued runs a step of it: so many steps however slow
// the machine, where a span of time says nothing of how many.
static void let_reclaim(void)
{
    static uint32_t word = 1; // in .data: already paid for
    for (int i = 0; i < 100; i++)
        EXPECT(vx_addr_wait(&word, 1, now() + MS, 0, 0) == VX_TIMED_OUT);
}

// Spends the budget until not the smallest object can be made.
static void exhaust(struct handle e, struct handle signal)
{
    struct handle p = {};
    for (uint64_t pages = 256; pages; pages /= 2) {
        while (vx_mem_create(pages, VX_MEM_EAGER, 0, &p) == VX_OK) {
        }
    }
    for (enum maker w = MAKE_MEMORY; w < MAKERS; w++)
        EXPECT_STATUS(VX_BUDGET, drain(w, e, signal));
    // A refused fill, or a counter's refused page, gives its memory object
    // back from a queue, later: take that too, until rounds with reclaim between
    // find nothing. With doorbells alone: they are as small as any object, and a
    // refusal of one leaves nothing to come back. After this nothing is owed,
    // and what is left pays for no object, so no refusal below owes any either.
    for (unsigned quiet = 0; quiet < 4;) {
        let_reclaim();
        bool made = false;
        while (make(MAKE_DOORBELL, e, signal) == VX_OK)
            made = true;
        quiet = made ? 0 : quiet + 1;
    }
}

static int spent(void)
{
    touch_stack();
    struct handle e = {}, pager = {}, signal = {}, counter = {}, set = {}, domain = {}, paged = {},
                  source = {}, pending = {}, stop = {}, p = {};
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&e));
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&pager));
    EXPECT_STATUS(VX_OK, vx_signal_create(&signal));
    EXPECT_STATUS(VX_OK, vx_counter_create(0, &counter));
    EXPECT_STATUS(VX_OK, vx_waitset_create(&set));
    EXPECT_STATUS(VX_OK, vx_domain_create(0, 5, 32, &domain));
    EXPECT_STATUS(VX_OK, vx_mem_create_from(pager, 1, 1 << 20, VX_MEM_PAGED, 0, &paged));
    EXPECT_STATUS(VX_OK, vx_mem_create(1, VX_MEM_EAGER, 0, &source));
    struct handle sched = idle_sched(), own = idle_sched(), thread = unstarted(domain, sched),
                  mine = unstarted(vx_self(), own);
    struct handle filled = {}, watched[SOURCES_PER_SET];
    EXPECT_STATUS(VX_OK, vx_waitset_create(&filled));
    for (unsigned i = 0; i < SOURCES_PER_SET; i++)
        EXPECT_STATUS(VX_OK, vx_signal_create(&watched[i]));
    VX_INCOMING(in);
    EXPECT_STATUS(VX_OK, vx_call_start(e, &hello, 0, &pending));
    EXPECT_STATUS(VX_OK, vx_recv(e, &in, 1, 0));
    // Never touched: each use by the kernel would need a page.
    uint64_t fresh = mapped(8, nullptr);
    void *f = (void *)(uintptr_t)fresh;
    static uint64_t here;
    EXPECT_STATUS(VX_OK, vx_debug_stop(mine, &stop));

    exhaust(e, signal);
    for (enum maker w = MAKE_ENDPOINT; w < MAKERS; w++)
        EXPECT_STATUS(VX_BUDGET, make(w, e, signal));

    EXPECT_STATUS(VX_BUDGET, vx_call_start(e, &hello, 0, &p));
    struct vx_msg reply;
    EXPECT_STATUS(VX_BUDGET, vx_ipc_call(e, f, &reply, 0, 0));
    EXPECT_STATUS(VX_BUDGET, vx_ipc_call(e, &hello, f, 0, 0));
    EXPECT_STATUS(VX_BUDGET, vx_call_start(e, f, 0, &p));
    // Raw: a wrapper's look at the page would be a fault, not a status.
    EXPECT_STATUS(VX_BUDGET, raw(VX_OP_recv, e.value, fresh, 1, 0));
    EXPECT_STATUS(VX_BUDGET, vx_reply(&in.token, f));
    EXPECT(in.token.value);
    EXPECT_STATUS(VX_BUDGET, raw(VX_OP_reply_recv, in.token.value, VX_PTR(&hello), e.value, fresh));
    EXPECT(in.token.value);
    EXPECT_STATUS(VX_BUDGET, vx_call_result(pending, f));
    EXPECT_STATUS(VX_BUDGET, vx_waitset_wait(set, f, 1, 1, 0, nullptr));
    // A registration is smaller than any object: what is left goes to them.
    // A refused fill's memory can still come back after exhaust() has stopped
    // looking (its queue is one core's, behind whatever else is on it), so this
    // too goes on until rounds with reclaim between find no room.
    unsigned filling = 0;
    for (unsigned quiet = 0; quiet < 4;) {
        let_reclaim();
        bool made = false;
        while (filling < SOURCES_PER_SET &&
               vx_waitset_watch(filled, watched[filling], 1, filling, 0) == VX_OK) {
            filling++;
            made = true;
        }
        while (make(MAKE_DOORBELL, e, signal) == VX_OK)
            made = true;
        quiet = made ? 0 : quiet + 1;
        if (filling == SOURCES_PER_SET) {
            // They all fit: free them and spend it all again.
            for (unsigned i = 0; i < SOURCES_PER_SET; i++)
                EXPECT_STATUS(VX_OK, vx_waitset_watch(filled, watched[i], 0, i, 0));
            filling = 0;
            quiet = 0;
            exhaust(e, signal);
        }
    }
    EXPECT_STATUS(VX_BUDGET, vx_waitset_watch(filled, watched[filling], 1, filling, 0));
    EXPECT_STATUS(VX_BUDGET, vx_waitset_watch(set, signal, 1, 1, 0));
    EXPECT_STATUS(VX_BUDGET, vx_domain_watch(domain, e, 1));
    EXPECT_STATUS(VX_BUDGET, vx_pressure_bind((struct handle){}, signal, 1, 0));
    EXPECT_STATUS(VX_BUDGET, vx_addr_wait(f, 0, 1, 0, 0));
    EXPECT_STATUS(VX_BUDGET, vx_log_write(1, f, 4));
    EXPECT_STATUS(VX_BUDGET, vx_random_read(f, 4));
    EXPECT_STATUS(VX_BUDGET, vx_mem_dirty(paged, 0, 1, f, nullptr));
    EXPECT_STATUS(VX_BUDGET, vx_mem_supply(paged, 0, source, 0, 1, nullptr));
    EXPECT_STATUS(VX_BUDGET, vx_mem_fail(paged, 900000 * PAGE, 1));
    EXPECT_STATUS(VX_BUDGET, vx_debug_stop(thread, &p));
    EXPECT_STATUS(VX_BUDGET, vx_debug_get_regs(stop, f));
    EXPECT_STATUS(VX_BUDGET, vx_debug_set_regs(stop, f));
    EXPECT_STATUS(VX_BUDGET, vx_debug_read(stop, fresh, &here, 1));
    EXPECT_STATUS(VX_BUDGET, vx_debug_read(stop, (uintptr_t)&here, f, 1));
    EXPECT_STATUS(VX_BUDGET, vx_debug_write(stop, fresh, &here, 1));
    // The token outlived each refusal.
    EXPECT_STATUS(VX_OK, vx_reply(&in.token, &hello));
    return (int)failures;
}

// A handle table that is full to the last frame it has, in a domain that cannot
// pay for another, while there is budget for a call.
enum { FILLERS = 16, SPARES = 24 };

static void fill_table(struct handle signal)
{
    struct handle h = {};
    enum vx_status status;
    while ((status = vx_duplicate(signal, VX_R_GRANT, &h)) == VX_OK) {
    }
    EXPECT(status == VX_BUDGET);
}

static int cramped(void)
{
    touch_stack();
    struct handle e = {}, listening = {}, signal = {}, counter = {}, pending = {}, p = {};
    static struct handle filler[FILLERS], spare[SPARES];
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&e));
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&listening));
    EXPECT_STATUS(VX_OK, vx_signal_create(&signal));
    EXPECT_STATUS(VX_OK, vx_counter_create(0, &counter));
    for (unsigned i = 0; i < FILLERS; i++)
        filler[i] = weaker(signal, VX_R_GRANT);
    for (unsigned i = 0; i < SPARES; i++)
        EXPECT_STATUS(VX_OK, vx_doorbell_create(signal, 1, 2, &spare[i]));
    struct handle gift = weaker(signal, VX_R_GRANT);
    const struct vx_msg with_handle = {.words = 1, .handles = 1, .word = {gift.value}};
    struct handle peer = vx_startup_handle(PEER_ENDPOINT);
    struct vx_msg reply = {};
    VX_INCOMING(in);
    struct vx_thread receiver;
    start_receiver(&receiver, &listening);
    exhaust(e, signal);
    // Room for a few calls, less than a frame: the doorbells go from a queue.
    for (unsigned i = 0; i < SPARES; i++)
        EXPECT_STATUS(VX_OK, vx_close(&spare[i]));
    let_reclaim();
    unsigned n = FILLERS;

    // recv: no slot for the token, and the call stays.
    fill_table(signal);
    EXPECT_STATUS(VX_OK, vx_close(&filler[--n]));
    EXPECT_STATUS(VX_OK, vx_call_start(e, &hello, 0, &pending));
    EXPECT_STATUS(VX_BUDGET, vx_recv(e, &in, 1, 0));
    EXPECT_STATUS(VX_OK, vx_close(&filler[--n]));
    EXPECT_STATUS(VX_OK, vx_recv(e, &in, 1, 0));
    // call_result: no slot for the reply's handle. The reply freed the token's.
    EXPECT_STATUS(VX_OK, vx_reply(&in.token, &with_handle));
    fill_table(signal);
    EXPECT_STATUS(VX_BUDGET, vx_call_result(pending, &reply));
    EXPECT_STATUS(VX_REVOKED, vx_call_result(pending, &reply));
    EXPECT_STATUS(VX_OK, vx_close(&pending));
    // A sync call whose reply has one, and any new handle.
    fill_table(signal);
    EXPECT_STATUS(VX_BUDGET, vx_ipc_call(peer, &hello, &reply, late(), 0));
    EXPECT_STATUS(VX_BUDGET, vx_counter_page(counter, &p));
    // reply_recv: the call that wakes the receiver takes the last slot.
    EXPECT_STATUS(VX_OK, vx_close(&filler[--n]));
    EXPECT_STATUS(VX_OK, vx_call_start(listening, &hello, 0, &pending));
    EXPECT(vx_thread_join(&receiver) == VX_BUDGET);
    EXPECT_STATUS(VX_OK, vx_close(&pending));
    // The server's last.
    while (n)
        EXPECT_STATUS(VX_OK, vx_close(&filler[--n]));
    const struct vx_msg bye = {.words = 1};
    EXPECT_STATUS(VX_OK, vx_ipc_call(peer, &bye, &reply, late(), 0));
    return (int)failures;
}

int vx_main(void)
{
    const char *name = vx_arg(0);
    if (name && !memcmp(name, "nolog", 6))
        return nolog();
    if (name && !memcmp(name, "server", 7))
        return server();
    if (name && !memcmp(name, "spent", 6))
        return spent();
    if (name && !memcmp(name, "cramped", 8))
        return cramped();
    struct handle log = vx_startup_handle(VX_START_LOG);
    EXPECT(log.value != 0);
    find_self();
    check_numbers();
    check_handles(log);
    check_pager_arguments();
    check_call_arguments();
    check_log_and_random(log);
    check_pressure();
    check_debug();
    check_full_table();
    ends_well(start("nolog", 0, 256, nullptr), __LINE__);
    ends_well(start("spent", VX_AUTH_LOG, 768, nullptr), __LINE__);
    struct handle peer = {};
    EXPECT_STATUS(VX_OK, vx_endpoint_create(&peer));
    const struct vx_grant_spec serves = {PEER_ENDPOINT, peer, VX_R_ENDPOINT_REPLY};
    const struct vx_grant_spec calls = {PEER_ENDPOINT, peer, VX_R_ENDPOINT_CALL};
    struct handle serving = start("server", VX_AUTH_LOG, 512, &serves);
    ends_well(start("cramped", VX_AUTH_LOG, 768, &calls), __LINE__);
    ends_well(serving, __LINE__);
    vx_close(&peer);
    return failures ? 1 : 0;
}
