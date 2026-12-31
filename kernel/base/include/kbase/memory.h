// SPDX-License-Identifier: BSD-2-Clause
// Memory objects (M01-3 §2.2): pages in a tree, the list of the mappings of
// them, anonymous fill. Pagers and waiting are pager.c's.
#pragma once
#include <kbase/list.h>
#include <kbase/lock.h>
#include <kbase/object.h>

// A walk of a memory's mappings in steps (M01-3 §5). The cursor is a node in
// the list and must stay where it is until the walk ends. One walk at a time:
// only the operator walks.
struct walk {
    bool walking;
    struct list_node cursor;
    uint64_t va; // how far into the mapping at the cursor
    // The record va belongs to, by its serial: unmapped meanwhile, the next one
    // is met from its start. Not by address, which the next record made may get.
    uint64_t part;
};

// A resize in progress, zeroed to begin.
struct resize {
    bool started;
    struct walk walk;
    uint64_t pages; // the new size
    uint64_t at;    // how far the frames past it have been released
};

struct memory {
    struct object object;
    struct lock lock;
    uint32_t flags; // VX_MEM_*
    uint64_t pages, max_pages, trim_from;
    uint64_t tree;             // the root node's frame
    uint64_t reap;             // how far the destructor has come
    struct list_node mappings; // mapping records
    uint32_t writers;          // mappings with write access
    uint64_t base;             // a window's first address
    uint32_t attached;         // DMA attachments: no shrink while any
    // The one that is changing the memory, from its first step to its last
    // (M01-3 §2.2): VX_OP_mem_resize, supply, dirty, evict or fail; 0 for none.
    uint32_t operation;
    struct thread *operator; // donated to; null for the reclaim queue's resize
    bool abandoned;          // its caller went: the reclaim queue finishes it
    struct resize rest;
    // Paged memory (M01-3 §4.4).
    struct weak pager; // the endpoint its holes are asked of
    uint64_t cookie;
    struct list_node waiters;   // for a busy page or the operator
    struct list_node waking;    // woken a step at a time
    struct list_node withdrawn; // page requests to be taken back, lock dropped
    struct work_node wake_job;  // holds a ref while queued
    bool wake_queued;
};

// A leaf slot of the tree: the page's frame with flags, or a page request with
// SLOT_REQUEST, which is 32-byte aligned.
#define SLOT_PRESENT UINT64_C(1)
#define SLOT_BUSY UINT64_C(2)  // being evicted or cleaned: nobody new maps it
#define SLOT_DIRTY UINT64_C(4) // paged: written since mem_dirty last read it
#define SLOT_FAILED UINT64_C(8)
#define SLOT_REQUEST UINT64_C(16)
#define SLOT_FLAGS UINT64_C(31)
#define SLOT_FRAME (~(uint64_t)(PAGE_SIZE - 1))

// Output pages of a call, resolved and pinned before anything is consumed
// (M01-3 §4.3): at most a page of bytes, so two frames.
struct user_pins {
    uint64_t pa[2];
    uint32_t offset, length; // offset into the first
    uint8_t count, pinned;   // pinned: a bit a frame
};

// What mem_supply, mem_dirty, mem_evict and mem_fail keep between their steps.
struct pager_op {
    bool claimed;          // the memory's operator is this thread
    struct memory *source; // supply's, held
    uint64_t next;         // pages of the range done
    uint64_t result;       // filled or dropped
    uint64_t busy, report; // the chunk's pages: made busy, and to be reported
    uint32_t phase;
    struct walk walk;
    struct user_pins out; // dirty's bitmap
};

#define MEMORY_PAGES_MAX (UINT64_C(1) << 36)

void memory_register(void);
// One step of an abandoned resize, from the reclaim queue (space.c).
enum job_result space_resize_rest(struct memory *m);

// flags: VX_MEM_EAGER, EXEC, RESIZABLE, PAGED, UNCACHED, CONTIGUOUS. A resizable
// memory starts empty and grows to max; others have `pages` for good. An eager
// memory is whole only when memory_fill says so.
uint32_t memory_new(struct account *payer, uint64_t pages, uint32_t flags, uint64_t max,
                    struct memory **out);

// A contiguous memory whose run is of 2^order frames at least, and so aligned.
uint32_t memory_contiguous(struct account *payer, uint64_t pages, uint32_t flags, unsigned order,
                           struct memory **out);

// Not a flag of the interface: the pages are a range the kernel owns.
#define MEMORY_FIXED (1u << 31)
uint32_t memory_fixed(struct account *payer, uint64_t pa, uint64_t pages, struct memory **out);
// Fixed pages of n runs of `each` pages, one after another.
uint32_t memory_runs(struct account *payer, const uint64_t *pa, unsigned n, uint64_t each,
                     struct memory **out);
// A window's pages: fixed, no tree, mapped by type and never a call buffer.
#define MEMORY_WINDOW (1u << 30)
#define MEMORY_DEVICE (1u << 29)  // mapped Device
#define MEMORY_COMBINE (1u << 28) // mapped write-combining
uint32_t memory_window(struct account *payer, uint64_t pa, uint64_t pages, uint32_t type,
                       struct memory **out);

// Fills up to `step` pages from *next. *done when the memory is whole.
uint32_t memory_fill(struct memory *m, uint64_t *next, unsigned step, bool *done);

// Under m->lock. The leaf slot of page n, making the nodes on the way if
// `make`; null if there are none.
uint32_t memory_slot(struct memory *m, uint64_t n, bool make, uint64_t **slot);
// Under m->lock. A charged, zeroed frame for the memory.
uint32_t memory_frame(struct memory *m, uint64_t *pa);
// Under m->lock. The frame of a present page's slot is let go and the slot is
// emptied.
void memory_release_page(struct memory *m, uint64_t *slot);

// Under m->lock. The frame of page n, allocated and charged if absent and
// `alloc`. *pa is 0 for an absent page that was not to be allocated, and for a
// hole in paged memory, which only its pager fills.
uint32_t memory_page(struct memory *m, uint64_t n, bool alloc, uint64_t *pa);
// Under m->lock. One bounded step of releasing what the tree holds from page *at
// on, at most `step` pages of it; *at advances. True when the end is reached.
// `prune` frees each node as the walk leaves it: only for a walk from page 0.
bool memory_trim(struct memory *m, uint64_t *at, unsigned step, bool prune);
