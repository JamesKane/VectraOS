// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/counter.h>
#include <kbase/machine.h>
#include <kbase/sched.h>

static_assert(sizeof(struct counter_page) == sizeof(struct vx_counter_page));

static bool wake(struct wait_link *w, uint64_t value, uint64_t status)
{
    return wait_wake(wait_thread(&w->node), WAIT_EVENT, value, status);
}

static enum job_result walk(struct work_node *n)
{
    struct counter *c = CONTAINER_OF(n, struct counter, walk);
    bool more = false;
    {
        LOCKED(&c->lock);
        if (life_dead(&c->object.life))
            timeline_stop(&c->line); // the destructor wakes everyone
        else
            more = timeline_walk(&c->line, COUNTER_WAKES, wake);
    }
    if (more)
        return JOB_AGAIN;
    object_unpin(&c->object);
    return JOB_PARKED;
}

// Under the lock, the counter not dead.
static uint32_t post(struct counter *c, uint64_t value, uint64_t status)
{
    bool more;
    uint32_t result = timeline_post(&c->line, c->words, value, status, COUNTER_WAKES, wake, &more);
    if (result != VX_OK)
        return result;
    if (more) {
        life_wait_pin(&c->object.life);
        work_queue(&c->walk, QUEUE_NOTIFY);
    }
    source_changed(&c->object);
    return VX_OK;
}

uint32_t counter_signal(struct counter *c, uint64_t value, uint64_t status)
{
    LOCKED(&c->lock);
    if (life_dead(&c->object.life))
        return VX_REVOKED;
    return post(c, value, status);
}

uint32_t counter_wait(struct counter *c, uint64_t threshold, uint64_t deadline, uint64_t leeway,
                      uint64_t *value, uint64_t *status)
{
    lock_acquire(&c->lock);
    uint32_t result = VX_OK;
    if (life_dead(&c->object.life)) {
        result = VX_REVOKED;
    } else if (timeline_reached(&c->line, threshold)) {
        *value = c->line.value;
        *status = c->line.status;
    } else if ((result = wait_check(deadline, true)) == VX_OK) {
        sched_current()->wait.link.want = threshold;
        thread_block(&(struct wait_args){.list = &c->line.waiters,
                                         .lock = &c->lock,
                                         .source = &c->object,
                                         .deadline = deadline,
                                         .leeway = leeway,
                                         .outcome = OUTCOME_RESULT,
                                         .cancellable = true});
        return WAIT_BLOCKED;
    }
    lock_release(&c->lock);
    return result;
}

// The one page, filled and zeroed.
static uint32_t page_new(struct account *payer, struct memory **out, struct counter_page **words)
{
    struct memory *m;
    uint32_t status = memory_new(payer, 1, VX_MEM_EAGER, 0, &m);
    if (status != VX_OK)
        return status;
    uint64_t next = 0, pa = 0;
    bool done = false;
    while (status == VX_OK && !done)
        status = memory_fill(m, &next, 1, &done);
    if (status == VX_OK) {
        LOCKED(&m->lock);
        status = memory_page(m, 0, false, &pa);
    }
    if (status != VX_OK) {
        object_drop(&m->object);
        return status;
    }
    *out = m;
    *words = machine_phys(pa);
    return VX_OK;
}

uint32_t counter_new(struct account *payer, uint64_t value, struct counter **out)
{
    struct memory *page;
    struct counter_page *words;
    uint32_t status = page_new(payer, &page, &words);
    if (status != VX_OK)
        return status;
    struct object *o;
    status = object_new(VX_KIND_COUNTER, payer, &o);
    if (status != VX_OK) {
        object_drop(&page->object);
        return status;
    }
    struct counter *c = (struct counter *)o;
    c->lock = (struct lock)LOCK_INIT(RANK_SOURCE);
    timeline_init(&c->line, words, value);
    c->walk.step = walk;
    watchers_init(&c->watchers);
    c->page = page;
    c->words = words;
    *out = c;
    return VX_OK;
}

// Only the handles that may signal keep it from `gone`.
static void entry(struct object *o, struct object *owner, uint16_t entry_kind, uint32_t rights,
                  int delta)
{
    (void)owner;
    (void)entry_kind;
    struct counter *c = (struct counter *)o;
    if (!(rights & VX_R_COUNTER_SIGNAL))
        return;
    if (delta > 0) {
        atomic_fetch_add(&c->signalers, 1);
        return;
    }
    if (atomic_fetch_sub(&c->signalers, 1) != 1)
        return;
    LOCKED(&c->lock);
    // A status already set stays: VX_BUSY is no error here.
    if (!life_dead(&c->object.life))
        (void)post(c, c->line.value, VX_COUNTER_GONE);
}

// No handle and no hold is left; waiters have only pins.
static enum job_result destroy(struct object *o)
{
    struct counter *c = (struct counter *)o;
    {
        LOCKED(&c->lock);
        if (wait_end_list(&c->line.waiters, COUNTER_WAKES))
            return JOB_AGAIN;
    }
    source_end(o);
    object_drop(&c->page->object); // mappings of it hold their own
    return JOB_DESTROYED;
}

static struct lock *lock_of(struct object *o)
{
    return &((struct counter *)o)->lock;
}

static struct watchers *watchers_of(struct object *o)
{
    return &((struct counter *)o)->watchers;
}

static uint64_t level_of(struct object *o, uint64_t mask, uint64_t threshold)
{
    (void)mask;
    return timeline_reached(&((struct counter *)o)->line, threshold);
}

void counter_register(void)
{
    static const struct kind_ops ops = {
        .size = sizeof(struct counter), .queue = QUEUE_NOTIFY, .step = destroy, .entry = entry};
    static const struct source_ops source = {lock_of, watchers_of, level_of};
    object_register(VX_KIND_COUNTER, &ops);
    source_register(VX_KIND_COUNTER, &source);
}
