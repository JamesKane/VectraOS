// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/fault.h>
#include <kbase/ipc.h>
#include <kbase/sched.h>
#include <kbase/syscall.h>

// context[]: the end code if the call is lost.
enum { FAULT_CODE };

static uint64_t end_code(uint64_t va)
{
    return VX_END_FAULT | (va & ((UINT64_C(1) << 48) - 1));
}

static uint32_t verdict(const struct vx_msg *reply)
{
    // A verdict carries no handles: nothing would take them.
    if (reply->tag > VX_VERDICT_END_DOMAIN || reply->handles)
        return VX_INVALID;
    // The new program counter is range-checked (kernel invariant 10).
    if (reply->tag == VX_VERDICT_RESUME &&
        (reply->word[0] < VX_USER_LOW || reply->word[0] >= VX_USER_HIGH))
        return VX_INVALID;
    return VX_OK;
}

// The domain first, so that the thread's end is not taken for the domain's own.
static void end_domain(struct thread *t, uint64_t code)
{
    domain_kill(t->domain, VX_CAUSE_FAULT, code);
    thread_kill(t);
}

// The waiter's wait is claimed and it is not yet ready: it is ours to change.
static void apply_verdict(struct ipc_call *c, struct thread *t)
{
    // Closed unanswered, or the endpoint ended: as if there were none.
    if (c->s.status != VX_OK) {
        end_domain(t, c->context[FAULT_CODE]);
        return;
    }
    switch (c->msg.tag) {
    case VX_VERDICT_RESUME:
        machine_reg_set_pc(&t->regs, c->msg.word[0]);
        break;
    case VX_VERDICT_END_THREAD:
        // A domain whose last thread this is ends with this code, not a clean 0.
        t->exit_code = c->context[FAULT_CODE];
        thread_kill(t);
        break;
    case VX_VERDICT_END_DOMAIN:
        end_domain(t, c->msg.word[0]);
        break;
    default: // retry
        break;
    }
}

void fault_deliver(uint32_t kind, uint64_t va, unsigned access, uint64_t pc)
{
    static const struct ipc_kernel_ops ops = {.verdict = verdict, .wake = apply_verdict};
    struct thread *t = sched_current();
    struct domain *d = t->domain;
    struct weak w;
    uint64_t cookie;
    {
        LOCKED(&d->watch_lock);
        w = d->fault_endpoint;
        cookie = d->fault_cookie;
    }
    struct endpoint *e = w.kind ? (struct endpoint *)object_pin(w) : nullptr;
    if (e) {
        const struct vx_msg m = {
            .tag = VX_TAG_FAULT,
            .words = 9, // the last is the thread's handle
            .word = {t->id, kind, va, pc, machine_reg_sp(&t->regs), t->syndrome[0], t->syndrome[1],
                     access == VX_MAP_WRITE},
        };
        const uint64_t context[4] = {[FAULT_CODE] = end_code(va)};
        // A thread of an ending domain that faults again sends nothing more.
        uint32_t status = domain_is_live(d)
                              ? ipc_fault_call(e, cookie, &m, &ops, context, &t->object,
                                               VX_R_GRANT | VX_R_INSPECT | VX_R_DEBUG)
                              : VX_REVOKED;
        object_unpin(&e->object);
        if (status == WAIT_BLOCKED)
            return;
    }
    if (fault_report)
        fault_report(t->id, kind, va, pc);
    domain_kill(d, VX_CAUSE_FAULT, end_code(va));
    // Not back to the instruction, to fault until the walk marks the thread.
    sched_exit(end_code(va));
}
