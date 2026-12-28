// SPDX-License-Identifier: BSD-2-Clause
// A signal's bits and waiters, and the walk that hands bits to them (M02-1
// §4.5), all under the signal's lock. Apart from the lock it needs only the
// list, so the model checker runs it.
#pragma once
#include <kbase/list.h>

struct raise {
    uint64_t bits;
    struct list_node waiters; // of struct wait_link, in arrival order
    struct wait_link cursor;  // where a walk in steps has come to
    bool walking;             // the cursor is in the list
    bool again;               // a raise came during the walk: one more pass
};

// Claims the waiter's wait and gives it `got`; false if another claimed it.
typedef bool raise_wake(struct wait_link *w, uint64_t got);

static inline void raise_init(struct raise *r)
{
    *r = (struct raise){.cursor = {.cursor = true}};
    list_init(&r->waiters);
}

static inline uint64_t raise_take(struct raise *r, uint64_t mask)
{
    uint64_t got = r->bits & mask;
    r->bits &= ~got;
    return got;
}

// Looks at up to n waiters, from the cursor or the head. True if there are more
// to see: the cursor then marks the place.
static inline bool raise_walk(struct raise *r, unsigned n, raise_wake *wake)
{
    struct list_node *at = r->waiters.next;
    if (r->walking) {
        at = r->cursor.node.next;
        list_remove(&r->cursor.node);
    }
    while (r->bits) {
        if (at == &r->waiters) {
            if (!r->again)
                break;
            r->again = false;
            at = r->waiters.next;
            continue;
        }
        if (!n) {
            list_insert_before(at, &r->cursor.node);
            return r->walking = true;
        }
        n--;
        struct wait_link *w = CONTAINER_OF(at, struct wait_link, node);
        at = at->next; // waking unlinks it
        uint64_t got = w->cursor ? 0 : r->bits & w->want;
#ifdef RAISE_MUTATE_CLEAR_FIRST
        if (RAISE_MUTATE_CLEAR_FIRST)
            r->bits &= ~got;
#endif
        if (got && wake(w, got))
            r->bits &= ~got;
    }
    return r->walking = r->again = false;
}

// ORs the bits in and walks. A walk already under way is not restarted, so that
// raises cannot keep it from its end: it makes one more pass after this one.
static inline bool raise_post(struct raise *r, uint64_t bits, unsigned n, raise_wake *wake)
{
    r->bits |= bits;
    bool under_way = r->walking;
#ifdef RAISE_MUTATE_WALK_TWICE
    under_way = under_way && !RAISE_MUTATE_WALK_TWICE;
#endif
    if (under_way) {
        r->again = true;
        return false;
    }
    return raise_walk(r, n, wake);
}

static inline void raise_stop(struct raise *r)
{
    if (r->walking)
        list_remove(&r->cursor.node);
    r->walking = r->again = false;
}
