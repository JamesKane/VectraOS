// SPDX-License-Identifier: BSD-2-Clause
#include <abi/abi.h>
#include <kbase/lock.h>
#include <kbase/machine.h>
#include <rt/panic.h>

#define HELD_MAX 8

#if VX_DEBUG
static struct {
    uint8_t rank[HELD_MAX];
    unsigned n;
} held[VX_CORES_MAX];
#endif

void lock_acquire(struct lock *l)
{
#if VX_DEBUG
    unsigned core = machine_core();
    unsigned n = held[core].n;
    if (n == HELD_MAX || (n && held[core].rank[n - 1] >= l->rank))
        panic("lock order: rank %u taken while holding %u", (unsigned)l->rank,
              n ? (unsigned)held[core].rank[n - 1] : 0);
    held[core].rank[held[core].n++] = l->rank;
#endif
    uint16_t mine = atomic_fetch_add_explicit(&l->next, 1, memory_order_relaxed);
    while (atomic_load_explicit(&l->owner, memory_order_acquire) != mine)
        machine_spin();
}

void lock_release(struct lock *l)
{
#if VX_DEBUG
    unsigned core = machine_core();
    // Locks are released in any order; the ranks held stay sorted.
    unsigned i = held[core].n;
    while (i && held[core].rank[i - 1] != l->rank)
        i--;
    if (!i)
        panic("unlock of rank %u that is not held", (unsigned)l->rank);
    for (; i < held[core].n; i++)
        held[core].rank[i - 1] = held[core].rank[i];
    held[core].n--;
#endif
    uint16_t owner = atomic_load_explicit(&l->owner, memory_order_relaxed);
    atomic_store_explicit(&l->owner, (uint16_t)(owner + 1), memory_order_release);
}

unsigned lock_held(void)
{
#if VX_DEBUG
    return held[machine_core()].n;
#else
    return 0;
#endif
}
