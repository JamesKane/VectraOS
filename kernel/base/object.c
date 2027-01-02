// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/frame.h>
#include <kbase/list.h>
#include <kbase/lock.h>
#include <kbase/machine.h>
#include <kbase/object.h>
#include <rt/panic.h>
#include <rt/string.h>
#include <stdatomic.h>

#define FANOUT 512

// Two levels of frames of pointers, then frames of slots, so that a slot is
// found by index without a lock and never moves.
struct pool {
    struct lock lock;
    void **top; // FANOUT pointers to frames of FANOUT slot frames
    // Raised last, with release: what an acquire of it counts is set up.
    _Atomic uint32_t frames;
    struct object *free;
};

static struct pool pool[KIND_COUNT];
static struct kind_ops kinds[KIND_COUNT];

static struct queue {
    struct work_node *head, *tail;
} queues[VX_CORES_MAX][2];

void object_register(uint16_t kind, const struct kind_ops *ops)
{
    if (!kind || kind >= KIND_COUNT || ops->size < sizeof(struct object) || ops->size > PAGE_SIZE)
        panic("object: bad kind %u", (unsigned)kind);
    kinds[kind] = *ops;
    pool[kind].lock.rank = RANK_LEAF;
}

const struct kind_ops *object_ops(uint16_t kind)
{
    return &kinds[kind];
}

static uint32_t stride_of(uint16_t kind)
{
    return (kinds[kind].size + 63) & ~63u; // state saved by the hardware wants 64
}

static struct object *slot_at(uint16_t kind, uint32_t index)
{
    uint32_t per = PAGE_SIZE / stride_of(kind);
    uint32_t frame = index / per;
    uint8_t ***top = (uint8_t ***)pool[kind].top;
    return (struct object *)(top[frame / FANOUT][frame % FANOUT] + index % per * stride_of(kind));
}

// Adds a frame of free slots. Frames are taken with no leaf held, so two cores
// may both add one.
static bool grow(uint16_t kind)
{
    struct pool *p = &pool[kind];
    uint64_t slots = frame_alloc(0), middle = frame_alloc(0), top = 0;
    // With no frame counted there may be no top yet; with one there is.
    if (!atomic_load_explicit(&p->frames, memory_order_relaxed))
        top = frame_alloc(0);
    bool added = false;
    lock_acquire(&p->lock);
    if (!p->top && top) {
        p->top = machine_phys(top);
        top = 0;
    }
    if (p->top && slots &&
        atomic_load_explicit(&p->frames, memory_order_relaxed) < FANOUT * FANOUT) {
        void ***level = (void ***)p->top;
        uint32_t f = atomic_load_explicit(&p->frames, memory_order_relaxed);
        if (!level[f / FANOUT] && middle) {
            level[f / FANOUT] = machine_phys(middle);
            middle = 0;
        }
        if (level[f / FANOUT]) {
            uint8_t *page = machine_phys(slots);
            level[f / FANOUT][f % FANOUT] = page;
            slots = 0;
            uint32_t stride = stride_of(kind), per = PAGE_SIZE / stride;
            for (uint32_t i = per; i > 0; i--) {
                struct object *o = (struct object *)(page + (i - 1) * stride);
                o->kind = kind;
                o->index = f * per + i - 1;
                life_retire(&o->life); // generation 1, dead
                o->next_free = p->free;
                p->free = o;
            }
            atomic_store_explicit(&p->frames, f + 1, memory_order_release);
            added = true;
        }
    }
    lock_release(&p->lock);
    if (slots)
        frame_free(slots, 0);
    if (middle)
        frame_free(middle, 0);
    if (top)
        frame_free(top, 0);
    return added;
}

// The job node of an object: its kind's step.
static enum job_result object_step(struct work_node *n)
{
    struct object *o = CONTAINER_OF(n, struct object, job);
    enum job_result result = kinds[o->kind].step(o);
    if (result != JOB_DESTROYED)
        return result;
    object_unpin(o); // the destructor's
    return JOB_PARKED;
}

uint32_t object_new(uint16_t kind, struct account *payer, struct object **out)
{
    uint32_t size = stride_of(kind);
    uint32_t status = account_charge(payer, size);
    if (status != VX_OK)
        return status;
    struct pool *p = &pool[kind];
    struct object *o;
    for (;;) {
        lock_acquire(&p->lock);
        o = p->free;
        if (o)
            p->free = o->next_free;
        lock_release(&p->lock);
        if (o)
            break;
        if (!grow(kind)) {
            account_uncharge(payer, size);
            return VX_NO_MEMORY;
        }
    }
    uint32_t generation = life_generation(&o->life);
    // A stale pin may still look at the header's life word, which keeps the slot
    // dead until life_init.
    memset((uint8_t *)o + sizeof *o, 0, kinds[kind].size - sizeof *o);
    o->payer = payer;
    o->job = (struct work_node){.step = object_step};
    life_init(&o->life, generation);
    *out = o;
    return VX_OK;
}

// Dead and unpinned: the one caller that saw it so.
static void slot_free(struct object *o)
{
    struct account *payer = o->payer;
    uint32_t size = stride_of(o->kind);
    if (life_generation(&o->life) != LIFE_GENERATION_MAX - 1) { // else retired
        struct pool *p = &pool[o->kind];
        life_retire(&o->life);
        LOCKED(&p->lock);
        o->next_free = p->free;
        p->free = o;
    }
    account_uncharge(payer, size);
}

struct weak object_weak(struct object *o)
{
    return (struct weak){o->index, life_generation(&o->life), o->kind};
}

struct object *object_at(struct weak w)
{
    return slot_at(w.kind, w.index);
}

struct object *object_pin(struct weak w)
{
    struct pool *p = &pool[w.kind];
    uint32_t per = PAGE_SIZE / stride_of(w.kind);
    if (!w.generation || w.index / per >= atomic_load_explicit(&p->frames, memory_order_acquire))
        return nullptr;
    struct object *o = slot_at(w.kind, w.index);
    return life_pin(&o->life, w.generation) ? o : nullptr;
}

void object_unpin(struct object *o)
{
    if (life_unpin(&o->life))
        slot_free(o);
}

bool object_hold(struct object *o)
{
    return life_hold(&o->life);
}

void work_queue(struct work_node *n, enum job_queue queue)
{
    struct queue *q = &queues[machine_core()][queue];
    n->next = nullptr;
    if (q->tail)
        q->tail->next = n;
    else
        q->head = n;
    q->tail = n;
}

void object_queue(struct object *o, enum job_queue queue)
{
    work_queue(&o->job, queue);
}

void object_end(struct object *o)
{
    if (life_end(&o->life))
        object_queue(o, kinds[o->kind].queue);
}

void object_drop(struct object *o)
{
    if (!life_drop(&o->life))
        return;
    object_end(o);
    object_unpin(o); // the refs' pin
}

void object_end_unpublished(struct object *o)
{
    if (!life_drop(&o->life) || !life_end(&o->life))
        panic("object: not the only reference");
    // The end's pin, then the refs'. A weak reference a user can guess, such as
    // a thread id, may hold a pin of its own for a moment: then its unpin frees
    // the slot.
    object_unpin(o);
    object_unpin(o);
}

// One step of the job at the head, which is off the queue while it runs: a step
// may let another party queue the node.
static void run(enum job_queue queue)
{
    struct queue *q = &queues[machine_core()][queue];
    struct work_node *n = q->head;
    q->head = n->next;
    if (!q->head)
        q->tail = nullptr;
    switch (n->step(n)) {
    case JOB_AGAIN:
        n->next = q->head;
        q->head = n;
        if (!q->tail)
            q->tail = n;
        break;
    case JOB_RECLAIM:
        work_queue(n, QUEUE_RECLAIM);
        break;
    case JOB_DESTROYED: // object_step has seen to it
    case JOB_PARKED:
        break;
    }
}

bool object_work(unsigned steps, unsigned reclaim)
{
    struct queue *q = queues[machine_core()];
    while (steps && q[QUEUE_NOTIFY].head) {
        run(QUEUE_NOTIFY);
        steps--;
    }
    while (reclaim && q[QUEUE_RECLAIM].head) {
        run(QUEUE_RECLAIM);
        reclaim--;
    }
    return q[QUEUE_NOTIFY].head || q[QUEUE_RECLAIM].head;
}

void object_reset(void)
{
    memset(pool, 0, sizeof pool);
    memset(queues, 0, sizeof queues);
    for (unsigned k = 0; k < KIND_COUNT; k++)
        pool[k].lock.rank = RANK_LEAF;
}
