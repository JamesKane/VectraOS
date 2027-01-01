// SPDX-License-Identifier: BSD-2-Clause
// Ticket locks with ranks (M01-2 §5.1). A core takes a lock only if its rank is
// greater than that of every lock it holds; a debug build checks it.
#pragma once
#include <stdatomic.h>
#include <stdint.h>

enum lock_rank : uint8_t {
    RANK_LINES = 10,
    RANK_ADDRESS = 20,
    RANK_DOMAIN = 30,
    RANK_STREAM = 35,
    RANK_MEMORY = 40,
    RANK_EVENTS = 42, // an IOMMU's fault queue, taken before its unit's lock
    RANK_IOMMU = 45,
    RANK_SOURCE = 50,
    RANK_CALL = 55,
    RANK_WAITSET = 60,
    RANK_BIND = 64, // a thread's changes of Sched_Context
    RANK_SCHED = 65,
    RANK_DONATION = 68,
    RANK_RUNQUEUE = 70,
    RANK_DEADLINE = 75,
    RANK_THREAD = 80,
    RANK_LEAF = 90,
};

struct lock {
    _Atomic uint16_t next, owner;
    uint8_t rank;
};

#define LOCK_INIT(r) {.rank = (r)}

void lock_acquire(struct lock *l);
void lock_release(struct lock *l);
// Locks held by this core (debug builds), 0 otherwise.
unsigned lock_held(void);

// Released when the scope ends.
static inline void lock_cleanup(struct lock **l)
{
    lock_release(*l);
}
#define LOCK_JOIN_(a, b) a##b
#define LOCK_JOIN(a, b) LOCK_JOIN_(a, b)
#define LOCKED(l)                                                                                  \
    [[gnu::cleanup(lock_cleanup)]] struct lock *LOCK_JOIN(guard_, __LINE__) = (lock_acquire(l), (l))
