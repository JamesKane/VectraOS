// SPDX-License-Identifier: BSD-2-Clause
// Kill against the scheduler (M01-4 §4.2): the killer stores the mark and then
// reads the state; whoever moves the thread publishes where it is and then
// reads the mark. All seq_cst, so one side of each pair sees the other.
#pragma once
#include <check/mc.h>
#include <stdint.h>

// The killer: marks, and returns the state to act on.
static inline uint32_t kill_mark(mc_u32 *kill, mc_u32 *state)
{
    mc_store(kill, 1, memory_order_seq_cst);
    return mc_load(state, memory_order_seq_cst);
}

// The mover, after publishing: true if it has to end the thread.
static inline bool kill_marked(mc_u32 *kill)
{
#ifdef KILL_MUTATE_UNREAD
    if (KILL_MUTATE_UNREAD)
        return false;
#endif
    return mc_load(kill, memory_order_seq_cst);
}
