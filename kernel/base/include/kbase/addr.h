// SPDX-License-Identifier: BSD-2-Clause
// Address wait (M02-1 §4.5): a fixed table of buckets keyed by (memory, offset).
#pragma once
#include <kbase/space.h>
#include <kbase/wait.h>

// A wake that runs in steps, kept in thread->op. Its cursor is in the bucket's
// list while `walking`.
struct addr_walk {
    struct wait_link cursor;
    bool walking;
    struct space_key key;
    uint64_t limit; // waiters that arrived later are not woken
    uint64_t count, woken;
};

void addr_init(void);
// The current thread waits while the word at va holds `expected`. owner is a
// thread id, or 0: recorded for donation, which the caller's kind adds later.
// VX_WOULD_BLOCK, a status of wait_check, VX_INVALID, VX_BUDGET, VX_NO_MEMORY,
// WAIT_RESTART or WAIT_BLOCKED.
uint32_t addr_wait(struct space *s, uint64_t va, uint32_t expected, uint64_t deadline,
                   uint64_t leeway, uint64_t owner);
// Begins a wake of up to `count` waiters of the word at va.
uint32_t addr_walk_start(struct addr_walk *walk, struct space *s, uint64_t va, uint64_t count);
// One step: true when it is done and the cursor is out of the list.
bool addr_walk_step(struct addr_walk *walk);
// Its caller is gone: the cursor comes off, and the wake is cut short.
void addr_walk_abort(struct addr_walk *walk);
