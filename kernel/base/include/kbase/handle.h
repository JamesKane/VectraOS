// SPDX-License-Identifier: BSD-2-Clause
// Handle tables, one per domain (M01-2 §2.3). A value is a 24-bit slot and a
// 40-bit slot generation.
#pragma once
#include <kbase/lock.h>
#include <kbase/object.h>

#define HANDLE_SLOT_BITS 24
#define HANDLE_PAGES 121 // of 128 entries: at least VX_HANDLES_MAX

struct handle_entry;

struct handle_table {
    struct lock lock;           // a leaf
    struct handle_entry **page; // a frame of pointers to frames of entries
    uint32_t capacity, free, used;
    uint32_t free_slots, scan; // scan: how far closing all has come
    bool closed;
    struct object *owner; // the domain
    struct account *payer;
};

uint32_t handle_init(struct handle_table *t, struct object *owner, struct account *payer);

// Reserves n slots, all or none: VX_OK, VX_REVOKED, VX_LIMIT, VX_BUDGET or
// VX_NO_MEMORY.
uint32_t handle_reserve(struct handle_table *t, unsigned n, uint32_t slots[]);
void handle_unreserve(struct handle_table *t, unsigned n, const uint32_t slots[]);
// Takes over one of the caller's refs on o. On VX_REVOKED (the table closed) it
// drops it.
uint32_t handle_fill(struct handle_table *t, uint32_t slot, struct object *o, uint32_t rights,
                     uint64_t *value);
// Reserve and fill one.
uint32_t handle_install(struct handle_table *t, struct object *o, uint32_t rights, uint64_t *value);

// An object pinned by a lookup, unpinned by handle_release.
struct pinned {
    struct object *object;
    uint32_t rights;
};

// kinds is a mask of 1 << kind. VX_BAD_HANDLE for a value that is not current,
// or of a kind not asked for; VX_REVOKED for an ended object.
uint32_t handle_get(struct handle_table *t, uint64_t value, uint32_t kinds, struct pinned *out);
static inline void handle_release(struct pinned *p)
{
    if (p->object)
        object_unpin(p->object);
    p->object = nullptr;
}
#define PINNED [[gnu::cleanup(handle_release)]] struct pinned

uint32_t handle_close(struct handle_table *t, uint64_t value);
// Lowers an entry's rights to a subset of what it has.
uint32_t handle_attenuate(struct handle_table *t, uint64_t value, uint32_t rights);

// Reap: closes the table and up to `step` entries. True when none are left.
bool handle_close_all(struct handle_table *t, unsigned step);
void handle_destroy(struct handle_table *t);
