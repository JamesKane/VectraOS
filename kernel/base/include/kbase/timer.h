// SPDX-License-Identifier: BSD-2-Clause
// Deadlines (M01-4 §4.4, M02-1 §2.3): each core keeps its timers ordered by
// `latest`, and pops one once its deadline has passed. The order is a treap,
// so that removal takes logarithmic time and no deep recursion.
#pragma once
#include <stdatomic.h>
#include <stdint.h>

enum timer_kind : uint8_t {
    TIMER_THREAD, // a throttled thread's refill, or a wait's deadline
    TIMER_CALL,   // a call's: the popper owns the ref that membership held
};

struct timer {
    struct timer *left, *right;
    uint64_t deadline, latest; // latest = deadline + leeway
    uint32_t priority;         // the treap's
    _Atomic uint32_t core;     // whose heap
    enum timer_kind kind;
    // Written under that core's deadline lock, and set after `core`: a reader
    // under another core's lock that sees it set sees the core it moved to.
    _Atomic bool in_heap;
};

// The ordered set itself; the caller locks it.
void timer_heap_insert(struct timer **root, struct timer *t);
void timer_heap_remove(struct timer **root, struct timer *t); // it is in it
struct timer *timer_heap_first(struct timer *root);           // or null

// Into this core's heap; it is in none. Deadline lock (rank 75) not held.
// The kind is already set.
void timer_arm(struct timer *t, uint64_t deadline, uint64_t leeway);
// Takes it out of its heap. True for the caller that did: what membership held
// is now its.
bool timer_cancel(struct timer *t);
// What the timer interrupt does with a popped TIMER_CALL timer, no lock held.
void timer_set_call_expired(void (*expired)(struct timer *));
