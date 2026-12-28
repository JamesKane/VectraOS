// SPDX-License-Identifier: BSD-2-Clause
// A counter's value, status and waiters, and the walk that wakes them (M02-1
// §4.5), all under the counter's lock. The page is what waiters read without
// it: the status is stored before the value, so a reader that sees a value also
// sees the status that came with it. Apart from the lock it needs only the
// list and the checker's atomics, so the model checker runs it.
#pragma once
#include <abi/abi.h>
#include <check/mc.h>
#include <kbase/list.h>

// The layout is struct vx_counter_page's.
struct counter_page {
    mc_u64 value, status; // load the value with acquire, then the status
};

struct timeline {
    uint64_t value, status;   // as the page has them
    struct list_node waiters; // of struct wait_link; want is the threshold
    struct wait_link cursor;  // where a walk in steps has come to
    bool walking;             // the cursor is in the list
    bool again;               // a signal came during the walk: one more pass
};

// Claims the waiter's wait and gives it the two; false if another claimed it.
typedef bool timeline_wake(struct wait_link *w, uint64_t value, uint64_t status);

static inline void timeline_init(struct timeline *t, struct counter_page *page, uint64_t value)
{
    *t = (struct timeline){.value = value, .cursor = {.cursor = true}};
    list_init(&t->waiters);
    mc_store(&page->status, 0, memory_order_relaxed);
    mc_store(&page->value, value, memory_order_release);
}

static inline bool timeline_reached(const struct timeline *t, uint64_t threshold)
{
    return t->status || t->value >= threshold;
}

// Looks at up to n waiters, from the cursor or the head. True if there are more
// to see: the cursor then marks the place.
static inline bool timeline_walk(struct timeline *t, unsigned n, timeline_wake *wake)
{
    struct list_node *at = t->waiters.next;
    if (t->walking) {
        at = t->cursor.node.next;
        list_remove(&t->cursor.node);
    }
    for (;;) {
        if (at == &t->waiters) {
            if (!t->again)
                break;
            t->again = false;
            at = t->waiters.next;
            continue;
        }
        if (!n) {
            list_insert_before(at, &t->cursor.node);
            return t->walking = true;
        }
        n--;
        struct wait_link *w = CONTAINER_OF(at, struct wait_link, node);
        at = at->next; // waking unlinks it
        if (!w->cursor && timeline_reached(t, w->want))
            wake(w, t->value, t->status);
    }
    return t->walking = t->again = false;
}

// Raises the value and, if status is not 0, sets the status, then walks. VX_BUSY
// if the value would fall or the status is already set. *more as timeline_walk's
// result; a walk already under way is left to make one more pass.
static inline uint32_t timeline_post(struct timeline *t, struct counter_page *page, uint64_t value,
                                     uint64_t status, unsigned n, timeline_wake *wake, bool *more)
{
    *more = false;
    if (value < t->value || (status && t->status))
        return VX_BUSY;
    t->value = value;
    if (status)
        t->status = status;
#ifdef TIMELINE_MUTATE_VALUE_FIRST
    if (TIMELINE_MUTATE_VALUE_FIRST)
        mc_store(&page->value, t->value, memory_order_release);
#endif
    mc_store(&page->status, t->status, memory_order_relaxed);
    mc_store(&page->value, t->value, memory_order_release);
    if (t->walking)
        t->again = true;
    else
        *more = timeline_walk(t, n, wake);
    return VX_OK;
}

static inline void timeline_stop(struct timeline *t)
{
    if (t->walking)
        list_remove(&t->cursor.node);
    t->walking = t->again = false;
}
