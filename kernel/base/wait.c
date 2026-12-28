// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/donate.h>
#include <kbase/sched.h>

struct thread *wait_thread(struct list_node *node)
{
    return CONTAINER_OF(node, struct thread, wait.link.node);
}

uint32_t wait_status(enum wait_reason why)
{
    switch (why) {
    case WAIT_EVENT:
        return VX_OK;
    case WAIT_TIMEOUT:
        return VX_TIMED_OUT;
    case WAIT_CANCELED:
        return VX_CANCELED;
    default:
        return VX_REVOKED;
    }
}

uint32_t wait_check(uint64_t deadline, bool cancellable)
{
    if (deadline == 1)
        return VX_WOULD_BLOCK;
    if (deadline && deadline <= machine_now())
        return VX_TIMED_OUT;
    if (cancellable && atomic_exchange(&sched_current()->cancel, 0))
        return VX_CANCELED;
    return VX_OK;
}

void thread_block(const struct wait_args *a)
{
    struct thread *t = sched_current();
    struct thread_wait *w = &t->wait;
    w->lock = a->lock;
    w->outcome = a->outcome;
    w->resumed = false;
    w->result[0] = w->result[1] = 0;
    if (a->list) {
        list_insert_before(a->list, &w->link.node);
        w->linked = true;
    }
    w->source = a->source;
    if (w->source)
        life_wait_pin(&w->source->life);
    atomic_store(&t->state, THREAD_BLOCKED);
    if (a->deadline)
        timer_arm(&t->timer, a->deadline, a->leeway);
    // The last step: a waker finds the wait whole.
    uint64_t armed = wait_arm(&t->wait_word, a->cancellable);
    if (a->serial)
        *a->serial = WAIT_SERIAL(armed);
    lock_release(a->lock);
    // A mark stored before the word was armed found nothing to claim.
    if (atomic_load(&t->kill)) {
        if (wait_claim(&t->wait_word, armed, WAIT_KILLED))
            wait_finish(t, false);
    } else if (a->cancellable && atomic_load(&t->cancel)) {
        if (wait_claim(&t->wait_word, armed, WAIT_CANCELED))
            wait_finish(t, false);
    }
}

bool wait_claim_thread(struct thread *t, enum wait_reason why)
{
    return wait_claim(&t->wait_word, mc_load(&t->wait_word, memory_order_seq_cst), why);
}

bool wait_claim_serial(struct thread *t, uint64_t serial, enum wait_reason why)
{
    uint64_t seen = mc_load(&t->wait_word, memory_order_seq_cst);
    return WAIT_SERIAL(seen) == serial && wait_claim(&t->wait_word, seen, why);
}

void wait_finish(struct thread *t, bool held)
{
    struct thread_wait *w = &t->wait;
    enum wait_reason why = WAIT_REASON(mc_load(&t->wait_word, memory_order_relaxed));
    if (w->linked) {
        if (!held)
            lock_acquire(w->lock);
        list_remove(&w->link.node);
        w->linked = false;
        if (!held)
            lock_release(w->lock);
    }
    struct object *source = w->source;
    w->source = nullptr;
    if (source)
        object_unpin(source);
    timer_cancel(&t->timer);
    // Donation, to a call's holder or an address wait's owner, ends here
    // (M01-4 §4.5).
    donate_end(t);
    if (why != WAIT_KILLED && w->outcome == OUTCOME_RESULT) {
        uint64_t result[4] = {w->result[0], w->result[1]};
        machine_reg_result(&t->regs, wait_status(why), result);
    } else if (why != WAIT_KILLED && w->outcome == OUTCOME_REWIND) {
        machine_reg_rewind(&t->regs);
    }
    w->resumed = true;
    sched_wake(t, held);
}

bool wait_wake(struct thread *t, enum wait_reason why, uint64_t r0, uint64_t r1)
{
    if (!wait_claim_thread(t, why))
        return false;
    t->wait.result[0] = r0;
    t->wait.result[1] = r1;
    wait_finish(t, true);
    return true;
}

bool wait_end_list(struct list_node *list, unsigned step)
{
    // A wait that cannot be claimed belongs to a winner, which unlinks it.
    bool left = false;
    for (struct list_node *n = list->next, *next; n != list; n = next) {
        next = n->next;
        if (CONTAINER_OF(n, struct wait_link, node)->cursor)
            continue;
        if (!step) {
            left = true;
            break;
        }
        step--;
        if (!wait_wake(wait_thread(n), WAIT_SOURCE_ENDED, 0, 0))
            left = true;
    }
    return left;
}

bool wait_list_armed(const struct list_node *list)
{
    for (struct list_node *n = list->next; n != list; n = n->next) {
        if (!CONTAINER_OF(n, struct wait_link, node)->cursor &&
            wait_armed(mc_load(&wait_thread(n)->wait_word, memory_order_relaxed)))
            return true;
    }
    return false;
}

void wait_resumed(struct thread *t)
{
    if (!t->wait.resumed)
        return;
    t->wait.resumed = false;
    // Only the thread's own side consumes the mark (M01-4 §4.2).
    if (WAIT_REASON(mc_load(&t->wait_word, memory_order_relaxed)) == WAIT_CANCELED)
        atomic_store(&t->cancel, 0);
}

void thread_cancel(struct thread *t, bool clear)
{
    if (clear) {
        atomic_store(&t->cancel, 0);
        return;
    }
    atomic_store(&t->cancel, 1);
    if (wait_claim_marked(&t->wait_word, &t->cancel, WAIT_CANCELED))
        wait_finish(t, false);
}
