// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/addr.h>
#include <kbase/donate.h>
#include <kbase/sched.h>

#define BUCKETS 256
#define WALK_STEP 64

static struct bucket {
    struct lock lock;         // rank 20
    struct list_node waiters; // in arrival order, with walkers' cursors
    uint64_t arrivals;
} bucket[BUCKETS];

void addr_init(void)
{
    for (unsigned i = 0; i < BUCKETS; i++) {
        bucket[i] = (struct bucket){.lock = LOCK_INIT(RANK_ADDRESS)};
        list_init(&bucket[i].waiters);
    }
}

static struct bucket *bucket_of(const struct space_key *key)
{
    uint64_t h = (key->offset ^ (uint64_t)key->memory.index << 32) * UINT64_C(0x9E3779B97F4A7C15);
    return &bucket[h >> 56];
}

static bool same_key(const struct thread_wait *w, const struct space_key *key)
{
    return w->offset == key->offset && w->memory.index == key->memory.index &&
           w->memory.generation == key->memory.generation;
}

uint32_t addr_wait(struct space *s, uint64_t va, uint32_t expected, uint64_t deadline,
                   uint64_t leeway, uint64_t owner)
{
    struct space_key key;
    uint32_t status = space_key(s, va, true, &key);
    if (status != VX_OK)
        return status;
    struct bucket *b = bucket_of(&key);
    lock_acquire(&b->lock);
    uint32_t word;
    struct object *memory;
    if (!space_key_word(s, va, &key, &word, &memory)) {
        lock_release(&b->lock);
        return WAIT_RESTART;
    }
    status = word != expected ? VX_WOULD_BLOCK : wait_check(deadline, true);
    if (status != VX_OK) {
        lock_release(&b->lock);
        object_unpin(memory);
        return status;
    }
    struct thread_wait *w = &sched_current()->wait;
    w->memory = key.memory;
    w->offset = key.offset;
    w->arrival = ++b->arrivals;
    // Donation to `owner` (M01-4 §4.5) begins here and ends in wait_finish. The
    // id is the thread's slot and generation; one that has gone, or is of
    // another domain, takes nothing.
    w->owner = owner;
    if (owner) {
        struct object *o =
            object_pin((struct weak){(uint32_t)owner, (uint32_t)(owner >> 32), VX_KIND_THREAD});
        if (o) {
            struct thread *to = (struct thread *)o;
            // The slot may hold a thread still being made: its context is
            // stored after the rest is in place, and is null again once it has
            // ended.
            if (atomic_load(&to->sched) && to->domain == sched_current()->domain)
                donate_begin(sched_current(), to);
            object_unpin(o);
        }
    }
    thread_block(&(struct wait_args){.list = &b->waiters,
                                     .lock = &b->lock,
                                     .source = memory,
                                     .deadline = deadline,
                                     .leeway = leeway,
                                     .outcome = OUTCOME_RESULT,
                                     .cancellable = true});
    object_unpin(memory); // the wait has its own
    return WAIT_BLOCKED;
}

uint32_t addr_walk_start(struct addr_walk *walk, struct space *s, uint64_t va, uint64_t count)
{
    *walk = (struct addr_walk){.cursor = {.cursor = true}, .count = count};
    uint32_t status = space_key(s, va, false, &walk->key);
    if (status != VX_OK)
        return status;
    struct bucket *b = bucket_of(&walk->key);
    LOCKED(&b->lock);
    walk->limit = b->arrivals;
    return VX_OK;
}

bool addr_walk_step(struct addr_walk *walk)
{
    struct bucket *b = bucket_of(&walk->key);
    LOCKED(&b->lock);
    struct list_node *at = b->waiters.next;
    if (walk->walking) {
        at = walk->cursor.node.next;
        list_remove(&walk->cursor.node);
        walk->walking = false;
    }
    for (unsigned n = WALK_STEP; at != &b->waiters && walk->woken < walk->count; n--) {
        if (!n) {
            list_insert_before(at, &walk->cursor.node);
            walk->walking = true;
            return false;
        }
        struct wait_link *link = CONTAINER_OF(at, struct wait_link, node);
        at = at->next; // waking unlinks it
        if (link->cursor)
            continue;
        struct thread *t = wait_thread(&link->node);
        if (t->wait.arrival > walk->limit)
            break;
        if (same_key(&t->wait, &walk->key) && wait_wake(t, WAIT_EVENT, 0, 0))
            walk->woken++;
    }
    return true;
}

void addr_walk_abort(struct addr_walk *walk)
{
    if (!walk->walking)
        return;
    struct bucket *b = bucket_of(&walk->key);
    LOCKED(&b->lock);
    list_remove(&walk->cursor.node);
    walk->walking = false;
}
