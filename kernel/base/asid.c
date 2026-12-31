// SPDX-License-Identifier: BSD-2-Clause
#include <kbase/asid.h>
#include <kbase/lock.h>
#include <kbase/machine.h>

// A tag is generation:48, id:16.
static struct lock lock = LOCK_INIT(RANK_LEAF);
static _Atomic uint64_t generation = 1;
static uint32_t next = 1, count = 256;

void asid_init(uint32_t n)
{
    count = n;
    next = 1;
}

uint16_t asid_current(uint64_t tag)
{
    return tag >> 16 == atomic_load(&generation) ? (uint16_t)tag : 0;
}

enum asid_flush asid_flush_for(uint64_t tag, uint16_t *id)
{
    *id = asid_current(tag);
    return *id ? ASID_FLUSH_ID : tag ? ASID_FLUSH_ALL : ASID_FLUSH_NONE;
}

uint16_t asid_get(_Atomic uint64_t *tag)
{
    uint16_t id = asid_current(atomic_load(tag));
    if (id)
        return id;
    LOCKED(&lock);
    id = asid_current(atomic_load(tag));
    if (id)
        return id;
    if (next == count) {
        // The new generation first: a core that loads a root from here on asks
        // again. Then nobody keeps an old translation.
        atomic_fetch_add(&generation, 1);
        next = 1;
        machine_flush_all_cores();
    }
    id = (uint16_t)next++;
    atomic_store(tag, atomic_load(&generation) << 16 | id);
    return id;
}
