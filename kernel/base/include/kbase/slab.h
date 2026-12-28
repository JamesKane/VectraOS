// SPDX-License-Identifier: BSD-2-Clause
// Fixed-size records that are not objects (accounts, mappings, tree nodes of a
// list), cut from frames. Frames are not given back.
#pragma once
#include <kbase/lock.h>
#include <stddef.h>

struct slab {
    struct lock lock;
    uint32_t size; // at least a pointer, at most a frame
    void *free;
};

#define SLAB_INIT(bytes) {.lock = LOCK_INIT(RANK_LEAF), .size = (bytes)}

// A zeroed record, or null if there is no memory.
void *slab_alloc(struct slab *s);
void slab_free(struct slab *s, void *record);
// Forgets all records, when the frames are about to be reinitialised (tests).
void slab_reset(struct slab *s);
