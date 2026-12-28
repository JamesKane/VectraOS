// SPDX-License-Identifier: BSD-2-Clause
// The checker (host tests only). It runs a model's threads one at a time and
// tries every order of their atomic operations, depth first, up to a bound on
// forced switches. With store buffers, a thread's stores that are not seq_cst
// reach memory when the checker chooses, which shows a missing store-then-load
// barrier. Sequential consistency otherwise: what arm64 may reorder beyond that
// is argued per protocol.
#pragma once
#include <stddef.h>

#define MC_THREADS 4

struct mc_model {
    const char *name;
    void (*setup)(void); // before each execution, on the checker's thread
    void (*thread[MC_THREADS])(void);
    void (*done)(void); // after all threads finished
    bool store_buffers;
    unsigned preemptions; // 0: the default of 3
};

struct mc_result {
    unsigned long long executions;
    bool failed;
    const char *failure; // the first
};

// Marks the current execution as failed.
void mc_fail(const char *what);
#define MC_ASSERT(cond)                                                                            \
    do {                                                                                           \
        if (!(cond))                                                                               \
            mc_fail(#cond);                                                                        \
    } while (0)

// For a loop that waits on another thread: lets the others run.
void mc_yield(void);

struct mc_result mc_run(const struct mc_model *model);
