// SPDX-License-Identifier: BSD-2-Clause
// Sys (system §2): typed wrappers over vx_call, one for each operation, with
// the arguments and results in the order of M01-1 §3.4.
//
// A struct handle has one owner: vx_close and the token operations zero what
// they consume. Operations on an object take the handle by value.
#pragma once
#include <rt/panic.h>
#include <stddef.h>
#include <sys/call.h>

struct handle {
    vx_handle value; // 0 is none
};

// Answered once: replied, dropped (the caller is told canceled) or moved on
// with vx_token_keep. Debug builds panic on one that is lost.
struct reply_token {
    vx_handle value;
};

// What recv fills: struct vx_received with the token typed. Zero before the
// first receive; VX_INCOMING does that and checks the token at scope exit.
struct vx_incoming {
    uint64_t flags, cookie;
    struct reply_token token;
    uint64_t reserved;
    struct vx_msg msg;
};
static_assert(sizeof(struct vx_incoming) == sizeof(struct vx_received));
static_assert(offsetof(struct vx_incoming, token) == offsetof(struct vx_received, token));
static_assert(offsetof(struct vx_incoming, msg) == offsetof(struct vx_received, msg));

static inline void vx_token_check(const struct reply_token *token)
{
#if VX_DEBUG
    if (token->value)
        panic("a reply token was neither replied nor kept");
#else
    (void)token;
#endif
}

static inline void vx_incoming_check(struct vx_incoming *in)
{
    vx_token_check(&in->token);
}

#define VX_INCOMING(name) [[gnu::cleanup(vx_incoming_check)]] struct vx_incoming name = {}

// Moves the token to a new owner, who now has to answer it.
[[nodiscard]] static inline struct reply_token vx_token_keep(struct reply_token *token)
{
    struct reply_token kept = *token;
    token->value = 0;
    return kept;
}

struct vx_info_result {
    uint32_t kind, rights;
    uint64_t a, b;
};

struct vx_domain_status {
    uint64_t code;
    uint32_t cause; // enum vx_cause
    uint64_t cpu_ns, pages;
};

struct vx_thread_status {
    uint32_t state; // enum vx_thread_state
    uint64_t code, cpu_ns, id;
};

struct vx_sched_status {
    uint32_t kind, priority;
    uint32_t quantum_us, budget_us, period_us;
};

#define VX_SYS(op, a0, a1, a2, a3, a4, a5) vx_call(VX_OP_##op, (a0), (a1), (a2), (a3), (a4), (a5))

static inline enum vx_status vx_status_of(struct vx_result r)
{
    return (enum vx_status)r.status;
}

// The results of an operation that makes a handle, or returns one value.
static inline enum vx_status vx_to_handle(struct vx_result r, struct handle *out)
{
    out->value = r.status == VX_OK ? r.r1 : 0;
    return vx_status_of(r);
}

static inline enum vx_status vx_to_value(struct vx_result r, uint64_t *out)
{
    if (out)
        *out = r.r1;
    return vx_status_of(r);
}

#define VX_PTR(p) ((uint64_t)(uintptr_t)(p))

// ---- handles ----

static inline enum vx_status vx_close(struct handle *h)
{
    enum vx_status status = vx_status_of(VX_SYS(close, h->value, 0, 0, 0, 0, 0));
    h->value = 0;
    return status;
}

static inline enum vx_status vx_attenuate(struct handle h, uint32_t rights)
{
    return vx_status_of(VX_SYS(attenuate, h.value, rights, 0, 0, 0, 0));
}

static inline enum vx_status vx_duplicate(struct handle h, uint32_t rights, struct handle *out)
{
    return vx_to_handle(VX_SYS(copy, h.value, rights, 0, 0, 0, 0), out);
}

// A copy in another domain's table: the value is that domain's, not ours.
static inline enum vx_status vx_grant(struct handle h, uint32_t rights, struct handle domain,
                                      vx_handle *theirs)
{
    return vx_to_value(VX_SYS(copy, h.value, rights, domain.value, 0, 0, 0), theirs);
}

static inline enum vx_status vx_info(struct handle h, struct vx_info_result *out)
{
    struct vx_result r = VX_SYS(info, h.value, 0, 0, 0, 0, 0);
    *out = (struct vx_info_result){(uint32_t)r.r1, (uint32_t)r.r2, r.r3, r.r4};
    return vx_status_of(r);
}

static inline enum vx_status vx_destroy(struct handle h)
{
    return vx_status_of(VX_SYS(destroy, h.value, 0, 0, 0, 0, 0));
}

// ---- memory and mappings ----

// The general form; extra and object are as the flags say.
static inline enum vx_status vx_mem_create_from(struct handle object, uint64_t extra,
                                                uint64_t pages, uint32_t flags, uint64_t max,
                                                struct handle *out)
{
    return vx_to_handle(VX_SYS(mem_create, object.value, extra, pages, flags, max, 0), out);
}

// Anonymous memory. max is for VX_MEM_RESIZABLE only, else 0.
static inline enum vx_status vx_mem_create(uint64_t pages, uint32_t flags, uint64_t max,
                                           struct handle *out)
{
    return vx_mem_create_from((struct handle){}, 0, pages, flags, max, out);
}

static inline enum vx_status vx_mem_resize(struct handle memory, uint64_t pages, uint64_t *old)
{
    return vx_to_value(VX_SYS(mem_resize, memory.value, pages, 0, 0, 0, 0), old);
}

static inline enum vx_status vx_mem_supply(struct handle memory, uint64_t offset,
                                           struct handle source, uint64_t source_offset,
                                           uint64_t pages, uint64_t *filled)
{
    return vx_to_value(
        VX_SYS(mem_supply, memory.value, offset, source.value, source_offset, pages, 0), filled);
}

static inline enum vx_status vx_mem_dirty(struct handle memory, uint64_t offset, uint64_t pages,
                                          uint64_t *bitmap, uint64_t *looked)
{
    return vx_to_value(VX_SYS(mem_dirty, memory.value, offset, pages, VX_PTR(bitmap), 0, 0),
                       looked);
}

static inline enum vx_status vx_mem_evict(struct handle memory, uint64_t offset, uint64_t pages,
                                          uint64_t *dropped)
{
    return vx_to_value(VX_SYS(mem_evict, memory.value, offset, pages, 0, 0, 0), dropped);
}

static inline enum vx_status vx_mem_fail(struct handle memory, uint64_t offset, uint64_t pages)
{
    return vx_status_of(VX_SYS(mem_fail, memory.value, offset, pages, 0, 0, 0));
}

// lease 0 is the caller's own domain.
static inline enum vx_status vx_pressure_bind(struct handle lease, struct handle signal,
                                              uint64_t bits, uint64_t low_pages)
{
    return vx_status_of(VX_SYS(pressure_bind, lease.value, signal.value, bits, low_pages, 0, 0));
}

static inline enum vx_status vx_map(struct handle domain, struct handle object, uint64_t offset,
                                    uint64_t length, uint64_t hint, uint32_t access,
                                    uint64_t *address)
{
    return vx_to_value(VX_SYS(map, domain.value, object.value, offset, length, hint, access),
                       address);
}

static inline enum vx_status vx_unmap(struct handle domain, uint64_t address, uint64_t length)
{
    return vx_status_of(VX_SYS(unmap, domain.value, address, length, 0, 0, 0));
}

static inline enum vx_status vx_protect(struct handle domain, uint64_t address, uint64_t length,
                                        uint32_t access)
{
    return vx_status_of(VX_SYS(protect, domain.value, address, length, access, 0, 0));
}

// ---- domains, threads, scheduling ----

static inline enum vx_status vx_domain_create(uint32_t authorities, uint32_t max_priority,
                                              uint64_t budget_pages, struct handle *out)
{
    return vx_to_handle(VX_SYS(domain_create, authorities, max_priority, budget_pages, 0, 0, 0),
                        out);
}

static inline enum vx_status vx_domain_kill(struct handle domain, uint64_t code)
{
    return vx_status_of(VX_SYS(domain_kill, domain.value, code, 0, 0, 0, 0));
}

static inline enum vx_status vx_domain_info(struct handle domain, struct vx_domain_status *out)
{
    struct vx_result r = VX_SYS(domain_info, domain.value, 0, 0, 0, 0, 0);
    *out = (struct vx_domain_status){r.r1, (uint32_t)r.r2, r.r3, r.r4};
    return vx_status_of(r);
}

static inline enum vx_status vx_fault_bind(struct handle domain, struct handle endpoint,
                                           uint64_t cookie)
{
    return vx_status_of(VX_SYS(fault_bind, domain.value, endpoint.value, cookie, 0, 0, 0));
}

static inline enum vx_status vx_domain_watch(struct handle domain, struct handle endpoint,
                                             uint64_t cookie)
{
    return vx_status_of(VX_SYS(domain_watch, domain.value, endpoint.value, cookie, 0, 0, 0));
}

static inline enum vx_status vx_thread_create(struct handle domain, struct handle sched,
                                              uint64_t entry, uint64_t sp, uint64_t arg,
                                              uint64_t tls, struct handle *out, uint64_t *id)
{
    struct vx_result r = VX_SYS(thread_create, domain.value, sched.value, entry, sp, arg, tls);
    if (id)
        *id = r.r2;
    return vx_to_handle(r, out);
}

static inline enum vx_status vx_thread_start(struct handle thread)
{
    return vx_status_of(VX_SYS(thread_start, thread.value, 0, 0, 0, 0, 0));
}

[[noreturn]] static inline void vx_thread_exit(uint64_t code, uint32_t *clear)
{
    VX_SYS(thread_exit, code, VX_PTR(clear), 0, 0, 0, 0);
    __builtin_trap();
}

static inline uint64_t vx_thread_self(void)
{
    return VX_SYS(thread_self, 0, 0, 0, 0, 0, 0).r1;
}

static inline enum vx_status vx_thread_set_tls(uint64_t value)
{
    return vx_status_of(VX_SYS(thread_set_tls, value, 0, 0, 0, 0, 0));
}

static inline enum vx_status vx_thread_info(struct handle thread, struct vx_thread_status *out)
{
    struct vx_result r = VX_SYS(thread_info, thread.value, 0, 0, 0, 0, 0);
    *out = (struct vx_thread_status){(uint32_t)r.r1, r.r2, r.r3, r.r4};
    return vx_status_of(r);
}

static inline enum vx_status vx_sched_create(enum vx_sched_kind kind, uint32_t priority,
                                             uint32_t quantum_us, uint32_t budget_us,
                                             uint32_t period_us, struct handle *out)
{
    return vx_to_handle(VX_SYS(sched_create, kind, priority, quantum_us, budget_us, period_us, 0),
                        out);
}

static inline enum vx_status vx_sched_configure(struct handle sched, uint32_t priority,
                                                uint32_t quantum_us, uint32_t budget_us,
                                                uint32_t period_us)
{
    return vx_status_of(
        VX_SYS(sched_configure, sched.value, priority, quantum_us, budget_us, period_us, 0));
}

static inline enum vx_status vx_sched_info(struct handle sched, struct vx_sched_status *out)
{
    struct vx_result r = VX_SYS(sched_info, sched.value, 0, 0, 0, 0, 0);
    *out = (struct vx_sched_status){(uint32_t)r.r1, (uint32_t)(r.r1 >> 32), (uint32_t)r.r2,
                                    (uint32_t)r.r3, (uint32_t)r.r4};
    return vx_status_of(r);
}

static inline enum vx_status vx_sched_bind(struct handle thread, struct handle sched)
{
    return vx_status_of(VX_SYS(sched_bind, thread.value, sched.value, 0, 0, 0, 0));
}

static inline void vx_yield(void)
{
    VX_SYS(yield, 0, 0, 0, 0, 0, 0);
}

[[noreturn]] static inline void vx_domain_exit(uint64_t code)
{
    VX_SYS(domain_exit, code, 0, 0, 0, 0, 0);
    __builtin_trap();
}

// ---- waiting ----

static inline enum vx_status vx_addr_wait(const void *address, uint32_t expected, uint64_t deadline,
                                          uint64_t leeway, uint64_t owner)
{
    return vx_status_of(VX_SYS(addr_wait, VX_PTR(address), expected, deadline, leeway, owner, 0));
}

static inline enum vx_status vx_addr_wake(const void *address, uint64_t count, uint64_t *woken)
{
    return vx_to_value(VX_SYS(addr_wake, VX_PTR(address), count, 0, 0, 0, 0), woken);
}

static inline enum vx_status vx_signal_create(struct handle *out)
{
    return vx_to_handle(VX_SYS(signal_create, 0, 0, 0, 0, 0, 0), out);
}

static inline enum vx_status vx_signal_raise(struct handle signal, uint64_t bits)
{
    return vx_status_of(VX_SYS(signal_raise, signal.value, bits, 0, 0, 0, 0));
}

static inline enum vx_status vx_signal_wait(struct handle signal, uint64_t mask, uint64_t deadline,
                                            uint64_t leeway, uint64_t *bits)
{
    return vx_to_value(VX_SYS(signal_wait, signal.value, mask, deadline, leeway, 0, 0), bits);
}

static inline enum vx_status vx_doorbell_create(struct handle signal, uint64_t ring_bits,
                                                uint64_t gone_bits, struct handle *out)
{
    return vx_to_handle(VX_SYS(doorbell_create, signal.value, ring_bits, gone_bits, 0, 0, 0), out);
}

static inline enum vx_status vx_doorbell_ring(struct handle doorbell)
{
    return vx_status_of(VX_SYS(doorbell_ring, doorbell.value, 0, 0, 0, 0, 0));
}

static inline enum vx_status vx_counter_create(uint64_t initial, struct handle *out)
{
    return vx_to_handle(VX_SYS(counter_create, initial, 0, 0, 0, 0, 0), out);
}

static inline enum vx_status vx_counter_signal(struct handle counter, uint64_t value,
                                               uint32_t status)
{
    return vx_status_of(VX_SYS(counter_signal, counter.value, value, status, 0, 0, 0));
}

static inline enum vx_status vx_counter_wait(struct handle counter, uint64_t threshold,
                                             uint64_t deadline, uint64_t leeway, uint64_t *value,
                                             uint32_t *status)
{
    struct vx_result r = VX_SYS(counter_wait, counter.value, threshold, deadline, leeway, 0, 0);
    if (value)
        *value = r.r1;
    if (status)
        *status = (uint32_t)r.r2;
    return vx_status_of(r);
}

static inline enum vx_status vx_counter_page(struct handle counter, struct handle *memory)
{
    return vx_to_handle(VX_SYS(counter_page, counter.value, 0, 0, 0, 0, 0), memory);
}

static inline enum vx_status vx_waitset_create(struct handle *out)
{
    return vx_to_handle(VX_SYS(waitset_create, 0, 0, 0, 0, 0, 0), out);
}

// A mask of 0 removes; source 0 removes every registration with the cookie.
static inline enum vx_status vx_waitset_watch(struct handle set, struct handle source,
                                              uint64_t mask, uint64_t cookie, uint64_t threshold)
{
    return vx_status_of(VX_SYS(waitset_watch, set.value, source.value, mask, cookie, threshold, 0));
}

static inline enum vx_status vx_waitset_wait(struct handle set, struct vx_event *events,
                                             uint32_t max, uint64_t deadline, uint64_t leeway,
                                             uint64_t *count)
{
    return vx_to_value(VX_SYS(waitset_wait, set.value, VX_PTR(events), max, deadline, leeway, 0),
                       count);
}

// ---- calls ----

static inline enum vx_status vx_endpoint_create(struct handle *out)
{
    return vx_to_handle(VX_SYS(endpoint_create, 0, 0, 0, 0, 0, 0), out);
}

static inline enum vx_status vx_badge_create(struct handle endpoint, uint64_t cookie,
                                             struct handle *out)
{
    return vx_to_handle(VX_SYS(badge_create, endpoint.value, cookie, 0, 0, 0, 0), out);
}

// `to` is an endpoint or a badge.
static inline enum vx_status vx_ipc_call(struct handle to, const struct vx_msg *message,
                                         struct vx_msg *reply, uint64_t deadline, uint64_t leeway)
{
    return vx_status_of(
        VX_SYS(call, to.value, VX_PTR(message), VX_PTR(reply), deadline, leeway, 0));
}

static inline enum vx_status vx_call_start(struct handle to, const struct vx_msg *message,
                                           uint64_t deadline, struct handle *pending)
{
    return vx_to_handle(VX_SYS(call_start, to.value, VX_PTR(message), deadline, 0, 0, 0), pending);
}

static inline enum vx_status vx_call_result(struct handle pending, struct vx_msg *reply)
{
    return vx_status_of(VX_SYS(call_result, pending.value, VX_PTR(reply), 0, 0, 0, 0));
}

static inline enum vx_status vx_call_cancel(struct handle pending)
{
    return vx_status_of(VX_SYS(call_cancel, pending.value, 0, 0, 0, 0, 0));
}

static inline enum vx_status vx_recv(struct handle endpoint, struct vx_incoming *in,
                                     uint64_t deadline, uint64_t leeway)
{
    vx_token_check(&in->token);
    return vx_status_of(VX_SYS(recv, endpoint.value, VX_PTR(in), deadline, leeway, 0, 0));
}

// After a failed reply: is the token still in the table? It has no rights, so
// info answers NO_RIGHTS while it is there and BAD_HANDLE once consumed.
static inline bool vx_token_held(vx_handle token)
{
    return VX_SYS(info, token, 0, 0, 0, 0, 0).status != VX_BAD_HANDLE;
}

// The token is consumed on OK, or if the call had ended (REVOKED). On any other
// status it is still the caller's to answer.
static inline enum vx_status vx_reply(struct reply_token *token, const struct vx_msg *message)
{
    enum vx_status status = vx_status_of(VX_SYS(reply, token->value, VX_PTR(message), 0, 0, 0, 0));
    if (status == VX_OK || !vx_token_held(token->value))
        token->value = 0;
    return status;
}

// The token may be the one in `in`. A status from the receive half leaves the
// token zero; if the reply itself failed it may still be held.
static inline enum vx_status vx_reply_recv(struct reply_token *token, const struct vx_msg *message,
                                           struct handle endpoint, struct vx_incoming *in,
                                           uint64_t deadline, uint64_t leeway)
{
    struct reply_token answered = vx_token_keep(token);
    vx_token_check(&in->token);
    enum vx_status status = vx_status_of(VX_SYS(reply_recv, answered.value, VX_PTR(message),
                                                endpoint.value, VX_PTR(in), deadline, leeway));
    if (status != VX_OK && vx_token_held(answered.value))
        *token = answered;
    return status;
}

// Closes the token unanswered: the caller is told CANCELED.
static inline enum vx_status vx_token_drop(struct reply_token *token)
{
    struct handle h = {vx_token_keep(token).value};
    return vx_close(&h);
}

// flags 1 clears the mark.
static inline enum vx_status vx_thread_cancel(struct handle thread, uint32_t flags)
{
    return vx_status_of(VX_SYS(thread_cancel, thread.value, flags, 0, 0, 0, 0));
}

// ---- log, randomness, debug ----

static inline enum vx_status vx_log_write(uint8_t severity, const char *text, size_t length)
{
    return vx_status_of(VX_SYS(log_write, severity, VX_PTR(text), length, 0, 0, 0));
}

static inline enum vx_status vx_log_watch(struct handle log, struct handle signal, uint64_t bits)
{
    return vx_status_of(VX_SYS(log_watch, log.value, signal.value, bits, 0, 0, 0));
}

// The supervisor's heartbeat to the watchdog (kernel §4.5): the caller's domain
// needs VX_AUTH_HEARTBEAT, else VX_NO_RIGHTS. Sent every 2 s while the remote
// set answers.
static inline enum vx_status vx_heartbeat(void)
{
    return vx_status_of(VX_SYS(heartbeat, 0, 0, 0, 0, 0, 0));
}

// Tells the kernel the boot is committed (kernel §4.5); the heartbeat's authority.
static inline enum vx_status vx_boot_confirm(void)
{
    return vx_status_of(VX_SYS(heartbeat, VX_HEARTBEAT_CONFIRM, 0, 0, 0, 0, 0));
}

static inline enum vx_status vx_random_read(void *buffer, size_t length)
{
    return vx_status_of(VX_SYS(random_read, VX_PTR(buffer), length, 0, 0, 0, 0));
}

static inline enum vx_status vx_debug_stop(struct handle thread, struct handle *stop)
{
    return vx_to_handle(VX_SYS(debug_stop, thread.value, 0, 0, 0, 0, 0), stop);
}

// regs is struct vx_regs_arm64 or struct vx_regs_amd64.
static inline enum vx_status vx_debug_get_regs(struct handle stop, void *regs)
{
    return vx_status_of(VX_SYS(debug_get_regs, stop.value, VX_PTR(regs), 0, 0, 0, 0));
}

static inline enum vx_status vx_debug_set_regs(struct handle stop, const void *regs)
{
    return vx_status_of(VX_SYS(debug_set_regs, stop.value, VX_PTR(regs), 0, 0, 0, 0));
}

static inline enum vx_status vx_debug_read(struct handle stop, uint64_t address, uint64_t *buffer,
                                           size_t words)
{
    return vx_status_of(VX_SYS(debug_read, stop.value, address, VX_PTR(buffer), words, 0, 0));
}

static inline enum vx_status vx_debug_write(struct handle stop, uint64_t address,
                                            const uint64_t *buffer, size_t words)
{
    return vx_status_of(VX_SYS(debug_write, stop.value, address, VX_PTR(buffer), words, 0, 0));
}

// ---- hardware (kernel §3.7) ----

// rsdp: where the firmware's tables start.
static inline enum vx_status vx_lease_root(struct handle *out, uint64_t *rsdp)
{
    struct vx_result r = VX_SYS(lease_root, 0, 0, 0, 0, 0, 0);
    if (rsdp)
        *rsdp = r.r2;
    return vx_to_handle(r, out);
}

static inline enum vx_status vx_lease_derive(struct handle lease, const struct vx_lease_spec *spec,
                                             struct handle *out)
{
    return vx_to_handle(VX_SYS(lease_derive, lease.value, VX_PTR(spec), 0, 0, 0, 0), out);
}

// VX_BUSY when it began a quiesce (gone false) or has more to do.
static inline enum vx_status vx_lease_end(struct handle lease, bool gone)
{
    return vx_status_of(VX_SYS(lease_end, lease.value, gone, 0, 0, 0, 0));
}

static inline enum vx_status vx_lease_done(struct handle lease)
{
    return vx_status_of(VX_SYS(lease_done, lease.value, 0, 0, 0, 0, 0));
}

// type: 1 device, 2 write-combining, 3 cached. from: a lease, or a window to
// take part of.
static inline enum vx_status vx_window_create(struct handle from, uint64_t base, uint64_t length,
                                              uint32_t type, struct handle *out)
{
    return vx_to_handle(VX_SYS(window_create, from.value, base, length, type, 0, 0), out);
}

static inline enum vx_status vx_stream_notify(struct handle stream, struct handle signal,
                                              uint64_t bits)
{
    return vx_status_of(VX_SYS(stream_notify, stream.value, signal.value, bits, 0, 0, 0));
}

static inline enum vx_status vx_trace_rings(struct handle lease, struct handle *out)
{
    return vx_to_handle(VX_SYS(trace_rings, lease.value, 0, 0, 0, 0, 0), out);
}

static inline enum vx_status vx_trace_mask(struct handle lease, uint32_t mask)
{
    return vx_status_of(VX_SYS(trace_mask, lease.value, mask, 0, 0, 0, 0));
}

static inline enum vx_status vx_trap_create(struct handle lease, uint64_t mask, struct handle *out)
{
    return vx_to_handle(VX_SYS(trap_create, lease.value, mask, 0, 0, 0, 0), out);
}

static inline enum vx_status vx_trap_call(struct handle trap, uint32_t function, void *argument,
                                          uint64_t length)
{
    return vx_status_of(VX_SYS(trap_call, trap.value, function, (uintptr_t)argument, length, 0, 0));
}

// The writes a dying kernel makes to stop a device (kernel §3.7); count 0
// removes the window's.
static inline enum vx_status vx_quiesce_register(struct handle window,
                                                 const struct vx_quiesce_op *ops, uint32_t count)
{
    return vx_status_of(VX_SYS(quiesce_register, window.value, (uintptr_t)ops, count, 0, 0, 0));
}

static inline enum vx_status vx_line_wired(struct handle lease, uint32_t number, uint32_t flags,
                                           struct handle *out)
{
    return vx_to_handle(VX_SYS(line_wired, lease.value, number, flags, 0, 0, 0), out);
}

static inline enum vx_status vx_line_message(struct handle lease, uint32_t requester, bool msix,
                                             uint32_t count, struct vx_vector *vectors,
                                             struct handle *out)
{
    return vx_to_handle(
        VX_SYS(line_message, lease.value, requester, msix, count, VX_PTR(vectors), 0), out);
}

static inline enum vx_status vx_line_ack(struct handle line, uint64_t bits)
{
    return vx_status_of(VX_SYS(line_ack, line.value, bits, 0, 0, 0, 0));
}

static inline enum vx_status
vx_stream_create(struct handle lease, const struct vx_dma_identity *identity, struct handle *out)
{
    return vx_to_handle(VX_SYS(stream_create, lease.value, VX_PTR(identity), 0, 0, 0, 0), out);
}

// direction: VX_MAP_READ and VX_MAP_WRITE, as the device accesses.
static inline enum vx_status vx_stream_attach(struct handle stream, struct handle memory,
                                              uint64_t offset, uint64_t pages, uint32_t direction,
                                              struct vx_segment *segments, uint64_t *count)
{
    return vx_to_value(VX_SYS(stream_attach, stream.value, memory.value, offset, pages, direction,
                              VX_PTR(segments)),
                       count);
}

static inline enum vx_status vx_stream_detach(struct handle stream, uint64_t address,
                                              uint64_t pages)
{
    return vx_status_of(VX_SYS(stream_detach, stream.value, address, pages, 0, 0, 0));
}

static inline enum vx_status vx_stream_faults(struct handle stream, struct vx_stream_fault *out,
                                              uint32_t max, uint64_t *count)
{
    return vx_to_value(VX_SYS(stream_faults, stream.value, VX_PTR(out), max, 0, 0, 0), count);
}

static inline enum vx_status vx_stream_exclude(struct handle root, uint32_t segment,
                                               const struct vx_range *ranges, uint32_t count)
{
    return vx_status_of(VX_SYS(stream_exclude, root.value, segment, VX_PTR(ranges), count, 0, 0));
}
