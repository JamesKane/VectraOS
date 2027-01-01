// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/iommu.h>
#include <kbase/donate.h>
#include <kbase/ipc.h>
#include <kbase/sched.h>
#include <kbase/killmark.h>
#include <kbase/thread.h>
#include <rt/panic.h>
#include <rt/string.h>

#define CONTEXT_LOCKS 64

static struct lock context_locks[CONTEXT_LOCKS];

struct lock *sched_lock_of(const struct sched *s)
{
    return &context_locks[s->object.index % CONTEXT_LOCKS];
}

uint32_t sched_new(struct account *payer, uint32_t kind, uint32_t priority, uint32_t quantum_us,
                   uint32_t budget_us, uint32_t period_us, struct sched **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_SCHED, payer, &o);
    if (status != VX_OK)
        return status;
    struct sched *s = (struct sched *)o;
    s->kind = kind;
    s->priority = priority;
    s->quantum_ns = quantum_us * UINT64_C(1000);
    s->budget_ns = budget_us * UINT64_C(1000);
    s->period_ns = period_us * UINT64_C(1000);
    s->left_ns = s->budget_ns;
    s->refill_at = machine_now() + s->period_ns;
    *out = s;
    return VX_OK;
}

void sched_configure(struct sched *s, uint32_t priority, uint32_t quantum_us, uint32_t budget_us,
                     uint32_t period_us)
{
    struct thread *t;
    {
        LOCKED(sched_lock_of(s));
        bool unlimited = !s->budget_ns;
        s->priority = priority;
        s->quantum_ns = quantum_us * UINT64_C(1000);
        s->budget_ns = budget_us * UINT64_C(1000);
        s->period_ns = period_us * UINT64_C(1000);
        // Never a refill: a smaller budget cuts what is left; a context that
        // was unlimited starts full.
        if (unlimited) {
            s->left_ns = s->budget_ns;
            s->refill_at = machine_now() + s->period_ns;
        } else if (s->left_ns > s->budget_ns) {
            s->left_ns = s->budget_ns;
        }
        // A context dies only with no thread, so bound is alive under the lock.
        t = s->bound;
        if (t && !object_hold(&t->object))
            t = nullptr;
    }
    if (!t)
        return;
    thread_set_priority(t);
    if (!budget_us)
        sched_unthrottle(t);
    object_drop(&t->object);
}

// The priority its context and domain give it now; false with no context.
static bool context_priority(struct thread *t, uint8_t *out)
{
    for (;;) {
        struct sched *s = atomic_load(&t->sched);
        if (!s)
            return false;
        LOCKED(sched_lock_of(s));
        if (atomic_load(&t->sched) != s)
            continue;
        *out = (uint8_t)(s->priority < t->domain->max_priority ? s->priority
                                                               : t->domain->max_priority);
        return true;
    }
}

void thread_set_priority(struct thread *t)
{
    uint8_t p, now;
    // Stored outside the context's lock: read again afterwards, so that the
    // last to store has seen the last change.
    if (!context_priority(t, &p))
        return;
    do {
        SCHED_TEST_BETWEEN(t);
        donate_base(t, p);
        now = p;
    } while (context_priority(t, &p) && p != now);
    sched_requeue(t);
}

static enum job_result end_step(struct work_node *n)
{
    thread_finish(CONTAINER_OF(n, struct thread, end_job));
    return JOB_PARKED;
}

uint32_t thread_new(struct domain *d, struct sched *s, uint64_t entry, uint64_t sp, uint64_t arg,
                    uint64_t tls, struct thread **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_THREAD, d->account, &o);
    if (status != VX_OK)
        return status;
    struct thread *t = (struct thread *)o;
    t->state = THREAD_CREATED;
    t->core = t->queued_core = NO_CORE;
    // Never reused, and found again without a search: the slot and its
    // generation.
    t->id = (uint64_t)life_generation(&o->life) << 32 | o->index;
    t->tls = tls;
    t->timer.kind = TIMER_THREAD;
    t->wait.link.cursor = false;
    t->watch_lock = (struct lock)LOCK_INIT(RANK_SOURCE);
    t->bind_lock = (struct lock)LOCK_INIT(RANK_BIND);
    watchers_init(&t->watchers);
    t->end_job.step = end_step;
    machine_reg_init(&t->regs, entry, sp, arg);
    machine_fp_init(t->fp);
    if (!object_hold(&s->object)) {
        object_end_unpublished(o);
        return VX_REVOKED;
    }
    {
        // Counted in before it is bound: once `bound` names it, sched_configure
        // may hold a ref, and then it cannot be ended unpublished.
        LOCKED(sched_lock_of(s));
        if (s->bound)
            status = VX_BUSY;
        else if (!domstate_count_in(&d->state))
            status = VX_REVOKED;
        else
            s->bound = t;
    }
    if (status != VX_OK) {
        object_drop(&s->object);
        object_end_unpublished(o);
        return status;
    }
    if (!object_hold(&d->object) || !object_hold(o))
        panic("thread: a new thread's holds");
    // The id can be guessed, so addr_wait may find the thread already: the
    // context is what publishes it, after the donation state and the domain.
    donate_thread_init(t, (uint8_t)(s->priority < d->max_priority ? s->priority : d->max_priority));
    t->domain = d;
    atomic_store(&t->sched, s);
    thread_set_priority(t); // a configure that ran before the store
    bool killed;
    {
        LOCKED(&d->thread_lock);
        t->in_domain.next = d->threads.next;
        t->in_domain.prev = &d->threads;
        d->threads.next->prev = &t->in_domain;
        d->threads.next = &t->in_domain;
        d->has_threads = true;
        // Counted in before a kill: the walk may already be past the head.
        killed = DOMSTATE_PHASE(mc_load(&d->state, memory_order_acquire)) != DOMAIN_LIVE;
    }
    if (killed)
        thread_kill(t);
    *out = t;
    return VX_OK;
}

uint32_t thread_bind(struct thread *t, struct sched *s)
{
    if (!object_hold(&s->object))
        return VX_REVOKED;
    uint32_t status = VX_OK;
    struct sched *old = nullptr;
    bool moved = false;
    {
        // The thread's context changes only under this.
        LOCKED(&t->bind_lock);
        old = atomic_load(&t->sched);
        // Read once: a finish that begins after this waits for the lock, and
        // takes whatever is bound here away again.
        bool alive = old && atomic_load(&t->state) != THREAD_EXITED;
        {
            LOCKED(sched_lock_of(s));
            if (s->bound && s->bound != t)
                status = VX_BUSY;
            else if (alive)
                s->bound = t;
        }
        // A finished thread is given no context.
        if (status == VX_OK && alive && old != s) {
            LOCKED(sched_lock_of(old));
            atomic_store(&t->sched, s);
            old->bound = nullptr;
            moved = true;
        }
    }
    if (!moved) {
        // Bound to s already, or not bound: the hold just taken is not kept.
        object_drop(&s->object);
        return status;
    }
    object_drop(&old->object);
    thread_set_priority(t);
    sched_unthrottle(t);
    return VX_OK;
}

void thread_release_op(struct thread *t)
{
    struct op *op = &t->op;
    addr_walk_abort(&op->walk);
    ipc_release_op(t);
    pager_abandon(t);
    if (op->doomed)
        object_drop(op->doomed);
    // Neither waits nor unpins: the stream's job does.
    if (op->attach)
        stream_attach_abort(op->attach);
    if (op->detach)
        stream_detach_abort(op->detach);
    space_unpin(&op->out);
    if (op->memory) {
        // At most one of these has anything of its own.
        space_resize_abort(op->memory, &op->resize);
        pager_op_abort(op);
        if (op->page.source)
            object_drop(&op->page.source->object);
        object_drop(&op->memory->object);
    }
    memset(op, 0, sizeof *op);
}

void thread_finish(struct thread *t)
{
    atomic_store(&t->state, THREAD_EXITED);
    thread_release_op(t);
    donate_retire(t);
    struct domain *d = t->domain;
    struct sched *s;
    {
        LOCKED(&t->bind_lock);
        s = atomic_load(&t->sched);
        if (s) {
            LOCKED(sched_lock_of(s));
            atomic_store(&t->sched, nullptr);
            s->bound = nullptr;
        }
    }
    if (s)
        object_drop(&s->object);
    {
        LOCKED(&d->thread_lock);
        t->in_domain.prev->next = t->in_domain.next;
        t->in_domain.next->prev = t->in_domain.prev;
    }
    // The last thread of a live domain ends it, with its own code.
    uint32_t word = mc_load(&d->state, memory_order_acquire);
    if (DOMSTATE_PHASE(word) == DOMAIN_LIVE && DOMSTATE_COUNT(word) == 1) {
        d->cause = VX_CAUSE_EXIT;
        d->end_code = t->exit_code;
    }
    if (domstate_count_out(&d->state))
        object_queue(&d->object, QUEUE_NOTIFY);
    {
        LOCKED(&t->watch_lock);
        source_changed(&t->object);
    }
    object_drop(&t->object); // its ref on itself
}

void thread_kill(struct thread *t)
{
    switch (kill_mark(&t->kill, &t->state)) {
    case THREAD_CREATED: {
        uint32_t created = THREAD_CREATED;
        if (atomic_compare_exchange_strong(&t->state, &created, THREAD_EXITED))
            thread_finish(t);
        break;
    }
    case THREAD_READY:
        if (sched_take_ready(t))
            thread_finish(t);
        break;
    case THREAD_RUNNING:
        machine_kick(atomic_load(&t->core));
        break;
    case THREAD_THROTTLED:
        if (sched_take_throttled(t))
            thread_finish(t);
        break;
    case THREAD_STOPPED:
        if (sched_take_stopped(t))
            thread_finish(t);
        break;
    case THREAD_BLOCKED:
        // The winner ends it instead of making it ready.
        if (wait_claim_marked(&t->wait_word, &t->kill, WAIT_KILLED))
            wait_finish(t, false);
        break;
    default:
        break;
    }
}

uint64_t thread_cpu(struct thread *t)
{
    return cputime_read(&t->cpu, machine_now);
}

// Handles with START: a thread never started ends with the last of them.
static void entry(struct object *o, struct object *owner, uint16_t entry_kind, uint32_t rights,
                  int delta)
{
    (void)owner;
    (void)entry_kind;
    struct thread *t = (struct thread *)o;
    if (!(rights & VX_R_THREAD_START))
        return;
    if (delta > 0) {
        atomic_fetch_add(&t->starters, 1);
    } else if (atomic_fetch_sub(&t->starters, 1) == 1 && atomic_load(&t->state) == THREAD_CREATED) {
        thread_kill(t);
    }
}

static enum job_result destroy(struct object *o)
{
    struct thread *t = (struct thread *)o;
    source_end(o);
    object_drop(&t->domain->object);
    return JOB_DESTROYED;
}

static struct lock *lock_of(struct object *o)
{
    return &((struct thread *)o)->watch_lock;
}

static struct watchers *watchers_of(struct object *o)
{
    return &((struct thread *)o)->watchers;
}

// Bit 0: exited.
static uint64_t level_of(struct object *o, uint64_t mask, uint64_t threshold)
{
    (void)threshold;
    return atomic_load(&((struct thread *)o)->state) == THREAD_EXITED ? mask & 1 : 0;
}

static enum job_result destroy_sched(struct object *o)
{
    (void)o;
    return JOB_DESTROYED;
}

void thread_register(void)
{
    static const struct kind_ops threads = {
        .size = sizeof(struct thread), .queue = QUEUE_NOTIFY, .step = destroy, .entry = entry};
    static const struct kind_ops contexts = {
        .size = sizeof(struct sched), .queue = QUEUE_NOTIFY, .step = destroy_sched};
    static const struct source_ops source = {lock_of, watchers_of, level_of};
    source_register(VX_KIND_THREAD, &source);
    object_register(VX_KIND_THREAD, &threads);
    object_register(VX_KIND_SCHED, &contexts);
    for (int i = 0; i < CONTEXT_LOCKS; i++)
        context_locks[i] = (struct lock)LOCK_INIT(RANK_SCHED);
}
