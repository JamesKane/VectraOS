// SPDX-License-Identifier: BSD-2-Clause
// A thread's CPU time in one word (M01-4 §4.8): bit 63 running; the rest the
// nanoseconds run, less the start time while running. A reader may add a time
// later than the one the stopping core took, so readings are also held at the
// highest one given out. Written over the model checker's atomics.
#pragma once
#include <check/mc.h>

struct cputime {
    mc_u64 word, seen;
};

#define CPUTIME_RUNNING (UINT64_C(1) << 63)

// The running core only, for both.
static inline void cputime_start(struct cputime *c, uint64_t now)
{
    uint64_t run = mc_load(&c->word, memory_order_relaxed);
    mc_store(&c->word, ((run - now) & ~CPUTIME_RUNNING) | CPUTIME_RUNNING, memory_order_release);
}

static inline void cputime_stop(struct cputime *c, uint64_t now)
{
    uint64_t run = mc_load(&c->word, memory_order_relaxed);
    mc_store(&c->word, (run + now) & ~CPUTIME_RUNNING, memory_order_release);
}

// Any core. `now` is read after the word.
static inline uint64_t cputime_read(struct cputime *c, uint64_t (*now)(void))
{
    uint64_t v = mc_load(&c->word, memory_order_acquire);
    if (v & CPUTIME_RUNNING)
        v += now();
    v &= ~CPUTIME_RUNNING;
#ifdef CPUTIME_MUTATION
    if (CPUTIME_MUTATION)
        return v;
#endif
    uint64_t seen = mc_load(&c->seen, memory_order_relaxed);
    while (v > seen) {
        if (mc_cas(&c->seen, &seen, v, memory_order_relaxed, memory_order_relaxed))
            return v;
    }
    return seen;
}
