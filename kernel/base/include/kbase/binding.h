// SPDX-License-Identifier: BSD-2-Clause
// Signals bound to something that happens under a leaf lock: a budget running
// low, a record in the log. The raise is deferred (M01-2 §5.1): the binding's
// work node goes on this core's notify queue, drained at kernel exit and tick.
// A table holds its signals weakly, and is under its owner's lock.
#pragma once
#include <kbase/lock.h>
#include <kbase/object.h>

#define VX_BINDINGS_MAX 16 // a scope (M01-1: pressure_bind, log_watch)

struct bindings;

struct binding {
    struct work_node node;
    struct bindings *table;
    struct weak signal;
    uint64_t bits;     // 0: the slot is free
    uint64_t low;      // the owner's: a pressure binding's threshold in bytes
    bool fire, queued; // a raise is owed; the node is on a queue
    bool below;        // the owner's: the threshold was passed and not passed back
};

struct bindings {
    struct lock *lock;
    struct account *payer; // of the table, or null for a static one
    uint32_t refs;         // the owner's, and one for each node on a queue
    struct binding slot[VX_BINDINGS_MAX];
};

void bindings_init(struct bindings *t, struct lock *lock, struct account *payer);
// A zeroed table from the pool, charged to payer by the caller; or null.
struct bindings *bindings_alloc(void);
// Under the lock. One binding per signal: replaces the signal's, or with bits 0
// removes it. VX_OK, with *out the binding or null, or VX_LIMIT.
uint32_t bindings_set(struct bindings *t, struct weak signal, uint64_t bits, struct binding **out);
// Under the lock: the signal is raised when the queue is next drained.
void binding_fire(struct binding *b);
// Under the lock: the owner lets go. True if the caller must now, with the lock
// released, call bindings_free.
bool bindings_release(struct bindings *t);
void bindings_free(struct bindings *t);
void bindings_reset(void); // tests
