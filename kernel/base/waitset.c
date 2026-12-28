// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/sched.h>
#include <kbase/slab.h>
#include <kbase/waitset.h>
#include <rt/string.h>

// In its set's slot, and on its source's list while the source lives: it then
// pins the source. Charged to the set's payer.
struct registration {
    struct list_node in_source;
    struct waitset *set;
    struct weak source;
    uint64_t mask, cookie, threshold, level; // level: under the set's lock
    bool gone;                               // the source ended: no link, no pin
};

static struct slab slab = SLAB_INIT(sizeof(struct registration));
static const struct source_ops *sources[VX_KIND_COUNT];

void waitset_reset(void)
{
    slab_reset(&slab);
}

void source_register(uint16_t kind, const struct source_ops *ops)
{
    sources[kind] = ops;
}

const struct source_ops *source_of(uint16_t kind)
{
    return sources[kind];
}

// Under the set's lock.
static void wake(struct waitset *s)
{
    struct list_node *n = s->waiter.next;
    while (n != &s->waiter) {
        struct list_node *next = n->next;
        wait_wake(wait_thread(n), WAIT_EVENT, 0, 0);
        n = next;
    }
}

void source_changed(struct object *o)
{
    const struct source_ops *ops = sources[o->kind];
    struct watchers *w = ops->watchers(o);
    for (struct list_node *n = w->list.next; n != &w->list; n = n->next) {
        struct registration *r = CONTAINER_OF(n, struct registration, in_source);
        LOCKED(&r->set->lock);
        r->level = ops->level(o, r->mask, r->threshold);
        if (r->level)
            wake(r->set);
    }
}

void source_end(struct object *o)
{
    const struct source_ops *ops = sources[o->kind];
    struct watchers *w = ops->watchers(o);
    LOCKED(ops->lock(o));
    while (!list_empty(&w->list)) {
        struct registration *r = CONTAINER_OF(w->list.next, struct registration, in_source);
        {
            LOCKED(&r->set->lock);
            r->gone = true;
            r->level = 0;
            list_remove(&r->in_source);
            w->count--;
            wake(r->set);
        }
        object_unpin(o); // the registration's: the destructor's keeps it
    }
}

static void record_free(struct waitset *s, struct registration *r)
{
    slab_free(&slab, r);
    account_uncharge(s->object.payer, sizeof *r);
}

// Under the set's lock. The slot of the source, or -1.
static int find(const struct waitset *s, struct weak source)
{
    for (unsigned i = 0; i < VX_SOURCES_PER_SET; i++) {
        const struct registration *r = s->reg[i];
        if (r && !r->gone && r->source.index == source.index &&
            r->source.generation == source.generation && r->source.kind == source.kind)
            return (int)i;
    }
    return -1;
}

// Under the set's lock.
static void slot_free(struct waitset *s, unsigned i)
{
    s->reg[i] = nullptr;
    s->generation[i]++;
}

// Removes slot i, which is used. Takes the set's lock held and releases it.
static void remove_slot(struct waitset *s, unsigned i)
{
    struct registration *r = s->reg[i];
    if (r->gone) {
        slot_free(s, i);
        lock_release(&s->lock);
        record_free(s, r);
        return;
    }
    // A second pin keeps the source while the locks are taken in order.
    struct object *o = object_at(r->source);
    life_wait_pin(&o->life);
    uint32_t generation = s->generation[i];
    lock_release(&s->lock);

    const struct source_ops *ops = sources[o->kind];
    bool freed = false, unlinked = false;
    lock_acquire(ops->lock(o));
    lock_acquire(&s->lock);
    if (s->generation[i] == generation) {
        r = s->reg[i];
        if (!r->gone) {
            list_remove(&r->in_source);
            ops->watchers(o)->count--;
            unlinked = true;
        }
        slot_free(s, i);
        freed = true;
    }
    lock_release(&s->lock);
    lock_release(ops->lock(o));
    if (freed)
        record_free(s, r);
    if (unlinked)
        object_unpin(o);
    object_unpin(o); // may be the last: after the unlocks
}

uint32_t waitset_watch(struct waitset *s, struct object *source, uint64_t mask, uint64_t cookie,
                       uint64_t threshold)
{
    if (!mask) {
        lock_acquire(&s->lock);
        int i = find(s, object_weak(source));
        if (i < 0)
            lock_release(&s->lock);
        else
            remove_slot(s, (unsigned)i);
        return VX_OK;
    }
    // Before the locks: no frame is taken under a wait set's.
    struct registration *r = nullptr;
    uint32_t short_of = account_charge(s->object.payer, sizeof *r);
    if (short_of == VX_OK && !(r = slab_alloc(&slab))) {
        account_uncharge(s->object.payer, sizeof *r);
        short_of = VX_NO_MEMORY;
    }
    const struct source_ops *ops = sources[source->kind];
    uint32_t status = VX_OK;
    {
        LOCKED(ops->lock(source));
        LOCKED(&s->lock);
        struct watchers *w = ops->watchers(source);
        int i = find(s, object_weak(source));
        struct registration *to = i < 0 ? nullptr : s->reg[i];
        if (life_dead(&source->life) || life_dead(&s->object.life)) {
            status = VX_REVOKED;
            to = nullptr;
        } else if (!to) {
            unsigned free = 0;
            while (free < VX_SOURCES_PER_SET && s->reg[free])
                free++;
            if (free == VX_SOURCES_PER_SET || w->count == VX_SETS_PER_SOURCE) {
                status = VX_LIMIT;
            } else if (!r) {
                status = short_of;
            } else {
                to = s->reg[free] = r;
                r = nullptr;
                to->set = s;
                to->source = object_weak(source);
                life_wait_pin(&source->life);
                list_insert_before(&w->list, &to->in_source);
                w->count++;
            }
        }
        if (to) {
            to->mask = mask;
            to->cookie = cookie;
            to->threshold = threshold;
            to->level = ops->level(source, mask, threshold);
            if (to->level)
                wake(s);
        }
    }
    if (r)
        record_free(s, r);
    return status;
}

bool waitset_unwatch_cookie(struct waitset *s, uint64_t cookie)
{
    lock_acquire(&s->lock);
    for (unsigned i = 0; i < VX_SOURCES_PER_SET; i++) {
        if (s->reg[i] && s->reg[i]->cookie == cookie) {
            remove_slot(s, i);
            return true;
        }
    }
    lock_release(&s->lock);
    return false;
}

static uint32_t report(struct waitset *s, const struct user_pins *out, uint64_t max,
                       uint64_t deadline, uint64_t leeway, uint64_t *count);

uint32_t waitset_wait(struct waitset *s, struct space *space, uint64_t out, uint64_t max,
                      uint64_t deadline, uint64_t leeway, uint64_t *count)
{
    if (!max || max > VX_EVENTS_MAX || out % 8)
        return VX_INVALID;
    // Pinned while the report is made: what is consumed for it is not lost.
    struct user_pins pins;
    uint32_t status = space_pin(space, out, max * sizeof(struct vx_event), &pins);
    if (status != VX_OK)
        return status;
    status = report(s, &pins, max, deadline, leeway, count);
    space_unpin(&pins);
    return status;
}

static uint32_t report(struct waitset *s, const struct user_pins *out, uint64_t max,
                       uint64_t deadline, uint64_t leeway, uint64_t *count)
{
    struct vx_event event[VX_EVENTS_MAX];
    struct {
        uint32_t slot, generation;
        bool gone;
    } from[VX_EVENTS_MAX];
    unsigned n = 0;
    lock_acquire(&s->lock);
    if (life_dead(&s->object.life)) {
        lock_release(&s->lock);
        return VX_REVOKED;
    }
    for (unsigned k = 0; k < VX_SOURCES_PER_SET && n < max; k++) {
        unsigned i = (s->next + k) % VX_SOURCES_PER_SET;
        const struct registration *r = s->reg[i];
        if (!r || (!r->gone && !r->level))
            continue;
        event[n] = (struct vx_event){.cookie = r->cookie,
                                     .bits = r->level,
                                     .kind = r->source.kind | (r->gone ? VX_EVENT_GONE : 0)};
        from[n].slot = i;
        from[n].generation = s->generation[i];
        from[n].gone = r->gone;
        n++;
    }
    if (!n) {
        uint32_t status = deadline == 1                 ? VX_WOULD_BLOCK
                          : wait_list_armed(&s->waiter) ? VX_BUSY
                                                        : wait_check(deadline, true);
        if (status != VX_OK) {
            lock_release(&s->lock);
            return status;
        }
        thread_block(&(struct wait_args){.list = &s->waiter,
                                         .lock = &s->lock,
                                         .source = &s->object,
                                         .deadline = deadline,
                                         .leeway = leeway,
                                         .outcome = OUTCOME_REWIND,
                                         .cancellable = true});
        return WAIT_BLOCKED;
    }
    lock_release(&s->lock);
    space_pins_write(out, 0, event, n * sizeof event[0]);
    // A source reported gone is forgotten now that the report is out.
    struct registration *done[VX_EVENTS_MAX];
    unsigned ended = 0;
    {
        LOCKED(&s->lock);
        s->next = (from[n - 1].slot + 1) % VX_SOURCES_PER_SET;
        for (unsigned k = 0; k < n; k++) {
            unsigned i = from[k].slot;
            if (from[k].gone && s->generation[i] == from[k].generation) {
                done[ended++] = s->reg[i];
                slot_free(s, i);
            }
        }
    }
    for (unsigned k = 0; k < ended; k++)
        record_free(s, done[k]);
    *count = n;
    return VX_OK;
}

uint32_t waitset_new(struct account *payer, struct waitset **out)
{
    struct object *o;
    uint32_t status = object_new(VX_KIND_WAITSET, payer, &o);
    if (status != VX_OK)
        return status;
    struct waitset *s = (struct waitset *)o;
    s->lock = (struct lock)LOCK_INIT(RANK_WAITSET);
    list_init(&s->waiter);
    *out = s;
    return VX_OK;
}

// One registration a step, then the waiter.
static enum job_result destroy(struct object *o)
{
    struct waitset *s = (struct waitset *)o;
    lock_acquire(&s->lock);
    for (unsigned i = 0; i < VX_SOURCES_PER_SET; i++) {
        if (s->reg[i]) {
            remove_slot(s, i);
            return JOB_AGAIN;
        }
    }
    bool more = wait_end_list(&s->waiter, 1);
    lock_release(&s->lock);
    return more ? JOB_AGAIN : JOB_DESTROYED;
}

void waitset_register(void)
{
    static const struct kind_ops ops = {
        .size = sizeof(struct waitset), .queue = QUEUE_NOTIFY, .step = destroy};
    object_register(VX_KIND_WAITSET, &ops);
}
