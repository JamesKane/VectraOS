// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/sched.h>
#include <kbase/signal.h>

static bool wake(struct wait_link *w, uint64_t got)
{
    sched_hint(true);
    bool woken = wait_wake(wait_thread(&w->node), WAIT_EVENT, got, 0);
    sched_hint(false);
    return woken;
}

static enum job_result walk(struct work_node *n)
{
    struct signal *s = CONTAINER_OF(n, struct signal, walk);
    bool more = false;
    {
        LOCKED(&s->lock);
        if (life_dead(&s->object.life))
            raise_stop(&s->raise); // the destructor wakes everyone
        else
            more = raise_walk(&s->raise, SIGNAL_WAKES, wake);
        source_changed(&s->object);
    }
    if (more)
        return JOB_AGAIN;
    object_unpin(&s->object);
    return JOB_PARKED;
}

void signal_raise(struct signal *s, uint64_t bits)
{
    LOCKED(&s->lock);
    if (life_dead(&s->object.life))
        return;
    if (raise_post(&s->raise, bits, SIGNAL_WAKES, wake)) {
        life_wait_pin(&s->object.life);
        work_queue(&s->walk, QUEUE_NOTIFY);
    }
    source_changed(&s->object);
}

uint32_t signal_wait(struct signal *s, uint64_t mask, uint64_t deadline, uint64_t leeway,
                     uint64_t *got)
{
    lock_acquire(&s->lock);
    uint32_t status = VX_OK;
    if (life_dead(&s->object.life)) {
        status = VX_REVOKED;
    } else if ((*got = raise_take(&s->raise, mask))) {
        source_changed(&s->object);
    } else if ((status = wait_check(deadline, true)) == VX_OK) {
        sched_current()->wait.link.want = mask;
        thread_block(&(struct wait_args){.list = &s->raise.waiters,
                                         .lock = &s->lock,
                                         .source = &s->object,
                                         .deadline = deadline,
                                         .leeway = leeway,
                                         .outcome = OUTCOME_RESULT,
                                         .cancellable = true});
        return WAIT_BLOCKED;
    }
    lock_release(&s->lock);
    return status;
}

uint32_t signal_new(struct account *payer, struct signal **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_SIGNAL, payer, &o);
    if (status != VX_OK)
        return status;
    struct signal *s = (struct signal *)o;
    s->lock = (struct lock)LOCK_INIT(RANK_SOURCE);
    raise_init(&s->raise);
    s->walk.step = walk;
    watchers_init(&s->watchers);
    *out = s;
    return VX_OK;
}

// No handle and no hold is left; waiters have only pins.
static enum job_result destroy_signal(struct object *o)
{
    struct signal *s = (struct signal *)o;
    {
        LOCKED(&s->lock);
        if (wait_end_list(&s->raise.waiters, SIGNAL_WAKES))
            return JOB_AGAIN;
    }
    source_end(o);
    return JOB_DESTROYED;
}

uint32_t doorbell_new(struct account *payer, struct signal *s, uint64_t ring, uint64_t gone,
                      struct doorbell **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_DOORBELL, payer, &o);
    if (status != VX_OK)
        return status;
    if (!object_hold(&s->object)) {
        object_end_unpublished(o);
        return VX_REVOKED;
    }
    struct doorbell *d = (struct doorbell *)o;
    d->signal = s;
    d->ring = ring;
    d->gone = gone;
    *out = d;
    return VX_OK;
}

// The last handle went: the peer hears.
static enum job_result destroy_doorbell(struct object *o)
{
    struct doorbell *d = (struct doorbell *)o;
    signal_raise(d->signal, d->gone);
    object_drop(&d->signal->object);
    return JOB_DESTROYED;
}

static struct lock *lock_of(struct object *o)
{
    return &((struct signal *)o)->lock;
}

static struct watchers *watchers_of(struct object *o)
{
    return &((struct signal *)o)->watchers;
}

static uint64_t level_of(struct object *o, uint64_t mask, uint64_t threshold)
{
    (void)threshold;
    return ((struct signal *)o)->raise.bits & mask;
}

void signal_register(void)
{
    static const struct kind_ops signals = {
        .size = sizeof(struct signal), .queue = QUEUE_NOTIFY, .step = destroy_signal};
    static const struct kind_ops doorbells = {
        .size = sizeof(struct doorbell), .queue = QUEUE_NOTIFY, .step = destroy_doorbell};
    static const struct source_ops source = {lock_of, watchers_of, level_of};
    object_register(VX_KIND_SIGNAL, &signals);
    object_register(VX_KIND_DOORBELL, &doorbells);
    source_register(VX_KIND_SIGNAL, &source);
}
