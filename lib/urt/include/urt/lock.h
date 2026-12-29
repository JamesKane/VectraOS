// SPDX-License-Identifier: BSD-2-Clause
// A lock among the threads of one program, sleeping on an address (kernel
// §3.6). Taking and leaving it uncontended makes no system call
// (lock.uncontended_calls).
#pragma once
#include <rt/export.h>
#include <stdatomic.h>
#include <stdint.h>

struct vx_mutex {
    _Atomic uint32_t word; // 0 free, 1 held, 2 held and waited for
};

// Every system call the locks of this program have made: the slow paths count
// theirs here, and the fast paths below have none.
VX_EXPORT extern _Atomic uint64_t vx_mutex_calls;

VX_EXPORT void vx_mutex_wait(struct vx_mutex *m);
VX_EXPORT void vx_mutex_wake(struct vx_mutex *m);

static inline void vx_mutex_lock(struct vx_mutex *m)
{
    uint32_t free = 0;
    if (!atomic_compare_exchange_strong_explicit(&m->word, &free, 1, memory_order_acquire,
                                                 memory_order_relaxed))
        vx_mutex_wait(m);
}

static inline void vx_mutex_unlock(struct vx_mutex *m)
{
    if (atomic_exchange_explicit(&m->word, 0, memory_order_release) == 2)
        vx_mutex_wake(m);
}
