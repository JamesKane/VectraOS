// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/debug.h>
#include <kbase/sched.h>

uint32_t debug_stop_new(struct account *payer, struct thread *t, struct stop **out)
{
    if (atomic_load(&t->state) == THREAD_EXITED)
        return VX_REVOKED;
    struct object *o;
    uint32_t status = object_new(VX_KIND_STOP, payer, &o);
    if (status != VX_OK)
        return status;
    struct stop *s = (struct stop *)o;
    s->lock = (struct lock)LOCK_INIT(RANK_LEAF);
    uint32_t clear = 0;
    if (!object_hold(&t->object))
        status = VX_REVOKED;
    else if (!atomic_compare_exchange_strong(&t->stop, &clear, 1)) {
        object_drop(&t->object);
        status = VX_BUSY;
    }
    if (status != VX_OK) {
        object_end_unpublished(o);
        return status;
    }
    s->thread = t;
    // After the mark: a core about to run it sees the mark, or is seen here
    // (sched.c). One that runs it now is brought in.
    if (atomic_load(&t->state) == THREAD_RUNNING && t != sched_current())
        machine_kick(atomic_load(&t->core));
    *out = s;
    return VX_OK;
}

void debug_resume(struct stop *s)
{
    {
        LOCKED(&s->lock);
        if (s->closed)
            return;
        s->closed = true;
        atomic_store(&s->thread->stop, 0);
    }
    sched_unstop(s->thread);
}

// Under the stop's lock and not closed, so the mark is set and a thread that is
// not running cannot reach user mode.
static uint32_t parked(struct thread *t, bool write, uint64_t *wait)
{
    *wait = 0;
    switch (atomic_load(&t->state)) {
    case THREAD_EXITED:
        return VX_REVOKED;
    case THREAD_RUNNING:
        return VX_BUSY;
    case THREAD_BLOCKED:
        // A call of its own may write its registers when it ends. A wait not
        // armed is being entered or ended: whoever does that writes them now.
        if (write)
            return VX_BUSY;
        *wait = mc_load(&t->wait_word, memory_order_seq_cst);
        return wait_armed(*wait) ? VX_OK : VX_BUSY;
    default:
        return VX_OK;
    }
}

uint32_t debug_get_regs(struct stop *s, void *regs)
{
    LOCKED(&s->lock);
    if (s->closed)
        return VX_REVOKED;
    struct thread *t = s->thread;
    uint64_t wait, after;
    uint32_t status = parked(t, false, &wait);
    if (status != VX_OK)
        return status;
    machine_regs_get(&t->regs, t->tls, regs);
    atomic_thread_fence(memory_order_seq_cst);
    // Woken while they were read: they may be half written.
    if (wait && (after = mc_load(&t->wait_word, memory_order_seq_cst)) != wait)
        return VX_BUSY;
    return VX_OK;
}

uint32_t debug_set_regs(struct stop *s, const void *regs)
{
    LOCKED(&s->lock);
    if (s->closed)
        return VX_REVOKED;
    struct thread *t = s->thread;
    uint64_t wait;
    uint32_t status = parked(t, true, &wait);
    if (status == VX_OK)
        machine_regs_set(&t->regs, &t->tls, regs);
    return status;
}

// Closing the one handle resumes: at once, not when the object is destroyed.
static void entry(struct object *o, struct object *owner, uint16_t entry_kind, uint32_t rights,
                  int delta)
{
    (void)owner;
    (void)entry_kind;
    (void)rights;
    struct stop *s = (struct stop *)o;
    if (delta > 0)
        atomic_fetch_add(&s->entries, 1);
    else if (atomic_fetch_sub(&s->entries, 1) == 1)
        debug_resume(s);
}

static enum job_result destroy(struct object *o)
{
    struct stop *s = (struct stop *)o;
    debug_resume(s);
    object_drop(&s->thread->object);
    return JOB_DESTROYED;
}

void debug_register(void)
{
    static const struct kind_ops ops = {
        .size = sizeof(struct stop), .queue = QUEUE_NOTIFY, .step = destroy, .entry = entry};
    object_register(VX_KIND_STOP, &ops);
}
