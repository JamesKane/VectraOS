// SPDX-License-Identifier: BSD-2-Clause
// Memory objects (M01-3 §2.2): pages in a tree, the list of the mappings of
// them, anonymous fill. Pagers come with M2.
#pragma once
#include <kbase/lock.h>
#include <kbase/object.h>

struct list_node {
    struct list_node *next, *prev;
};

// A resize in progress, zeroed to begin. A walk of the memory's mappings keeps
// its place with the cursor, which must stay where it is until the walk ends.
struct resize {
    bool started, walking;
    struct list_node cursor;
    uint64_t pages; // the new size
    uint64_t va;    // how far into the mapping at the cursor
};

struct memory {
    struct object object;
    struct lock lock;
    uint32_t flags; // VX_MEM_*
    uint64_t pages, max_pages, trim_from;
    uint64_t tree;             // the root node's frame
    struct list_node mappings; // mapping records
    uint32_t writers;          // mappings with write access
    bool resizing;             // one resize at a time
    bool abandoned;            // its caller went: the reclaim queue finishes it
    struct resize rest;
};

#define MEMORY_PAGES_MAX (UINT64_C(1) << 36)

void memory_register(void);
// One step of an abandoned resize, from the reclaim queue (space.c).
enum job_result space_resize_rest(struct memory *m);

// flags: VX_MEM_EAGER, EXEC, RESIZABLE, UNCACHED, CONTIGUOUS. A resizable
// memory starts empty and grows to max; others have `pages` for good. An eager
// memory is whole only when memory_fill says so.
uint32_t memory_new(struct account *payer, uint64_t pages, uint32_t flags, uint64_t max,
                    struct memory **out);

// Not a flag of the interface: the pages are a range the kernel owns.
#define MEMORY_FIXED (1u << 31)
uint32_t memory_fixed(struct account *payer, uint64_t pa, uint64_t pages, struct memory **out);

// Fills up to `step` pages from *next. *done when the memory is whole.
uint32_t memory_fill(struct memory *m, uint64_t *next, unsigned step, bool *done);

// Under m->lock. The frame of page n, allocated and charged if absent and
// `alloc`. *pa is 0 for an absent page that was not to be allocated.
uint32_t memory_page(struct memory *m, uint64_t n, bool alloc, uint64_t *pa);
// Under m->lock. Releases up to `step` present pages from page n on. True when
// none are left at or past n.
bool memory_trim(struct memory *m, uint64_t n, unsigned step);
