// SPDX-License-Identifier: BSD-2-Clause
#include <sys/sys.h>
#include <urt/lock.h>

_Atomic uint64_t vx_mutex_calls;

void vx_mutex_wait(struct vx_mutex *m)
{
    // Marked waited-for by whoever may sleep, so the holder wakes one.
    while (atomic_exchange_explicit(&m->word, 2, memory_order_acquire)) {
        atomic_fetch_add_explicit(&vx_mutex_calls, 1, memory_order_relaxed);
        vx_addr_wait(&m->word, 2, 0, 0, 0);
    }
}

void vx_mutex_wake(struct vx_mutex *m)
{
    atomic_fetch_add_explicit(&vx_mutex_calls, 1, memory_order_relaxed);
    vx_addr_wake(&m->word, 1, nullptr);
}
