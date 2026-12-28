// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/binding.h>
#include <kbase/list.h>
#include <kbase/signal.h>
#include <kbase/slab.h>

static struct slab slab = SLAB_INIT(sizeof(struct bindings));

static enum job_result raise(struct work_node *n)
{
    struct binding *b = CONTAINER_OF(n, struct binding, node);
    struct bindings *t = b->table;
    lock_acquire(t->lock);
    // Cleared before the raise, so that a trigger during it queues the node again.
    bool fire = b->fire && b->bits;
    struct weak signal = b->signal;
    uint64_t bits = b->bits;
    b->fire = b->queued = false;
    bool last = bindings_release(t);
    lock_release(t->lock);
    struct object *o = fire ? object_pin(signal) : nullptr;
    if (o) {
        signal_raise((struct signal *)o, bits);
        object_unpin(o);
    }
    if (last)
        bindings_free(t);
    return JOB_PARKED;
}

void bindings_init(struct bindings *t, struct lock *lock, struct account *payer)
{
    *t = (struct bindings){.lock = lock, .payer = payer, .refs = 1};
    for (unsigned i = 0; i < VX_BINDINGS_MAX; i++) {
        t->slot[i].node.step = raise;
        t->slot[i].table = t;
    }
}

struct bindings *bindings_alloc(void)
{
    return slab_alloc(&slab);
}

static bool ended(struct weak w)
{
    struct object *o = object_at(w);
    return life_generation(&o->life) != w.generation || life_dead(&o->life);
}

uint32_t bindings_set(struct bindings *t, struct weak signal, uint64_t bits, struct binding **out)
{
    struct binding *found = nullptr, *free = nullptr;
    for (unsigned i = 0; i < VX_BINDINGS_MAX; i++) {
        struct binding *b = &t->slot[i];
        // A signal that has ended takes its binding with it.
        if (b->bits && ended(b->signal))
            b->bits = 0;
        if (b->bits && b->signal.index == signal.index && b->signal.generation == signal.generation)
            found = b;
        else if (!b->bits && !free)
            free = b;
    }
    *out = nullptr;
    if (!found) {
        if (!bits)
            return VX_OK;
        if (!free)
            return VX_LIMIT;
        found = free;
        found->fire = false; // what was owed to another is not owed to this
        found->signal = signal;
    }
    found->bits = bits;
    if (bits)
        *out = found;
    return VX_OK;
}

void binding_fire(struct binding *b)
{
    b->fire = true;
    if (b->queued)
        return;
    b->queued = true;
    b->table->refs++;
    work_queue(&b->node, QUEUE_NOTIFY);
}

bool bindings_release(struct bindings *t)
{
    return !--t->refs;
}

void bindings_free(struct bindings *t)
{
    struct account *payer = t->payer;
    slab_free(&slab, t);
    account_uncharge(payer, sizeof *t);
}

void bindings_reset(void)
{
    slab_reset(&slab);
}
