// SPDX-License-Identifier: BSD-2-Clause
// A domain's address space: mapping records in an ordered tree and the page
// table that follows them (M01-3 §2.3, §4). Each leaf entry's access is within
// its record's, and a writable entry is never executable.
#pragma once
#include <kbase/lock.h>
#include <kbase/memory.h>
#include <kbase/pt.h>
#include <kbase/slab.h>

#define USER_BASE UINT64_C(0x200000)
#define USER_END UINT64_C(0x7F00000000)
#define SPACE_STEP 64

struct mapping;

struct space {
    struct lock lock;
    struct pt pt;
    struct mapping *root;
    uint32_t count;
    bool closed;               // being reaped: nothing is added (M01-2 §4.2)
    _Atomic uint64_t asid;     // the arch's tag for it, 0 for none yet
    _Atomic uint64_t cores[4]; // running it, where the arch needs to know
    struct object *owner;      // the domain
};

uint32_t space_init(struct space *s, struct object *owner, struct account *payer);

// Maps `pages` of m from page `offset`. hint 0 takes the lowest free range.
// access and ceiling are VX_MAP_*; the caller has checked them against the
// handle's rights. The caller has m pinned.
uint32_t space_map(struct space *s, struct memory *m, uint64_t offset, uint64_t pages,
                   uint64_t hint, unsigned access, unsigned ceiling, uint64_t *va);

// One step each of unmap and protect over [*va, *va + *pages * PAGE_SIZE):
// they advance both and are done when *pages is 0.
uint32_t space_unmap(struct space *s, uint64_t *va, uint64_t *pages);
uint32_t space_protect(struct space *s, uint64_t *va, uint64_t *pages, unsigned access);

enum fault_result {
    FAULT_DONE,       // run the instruction again
    FAULT_UNMAPPED,   // kind 1
    FAULT_PERMISSION, // kind 2
    FAULT_BUS,        // kind 3: past the memory's size
    FAULT_NO_MEMORY,  // kind 7
};

// access is one VX_MAP_*.
enum fault_result space_fault(struct space *s, uint64_t va, unsigned access);

// The kernel's copies to and from user memory: VX_OK, VX_INVALID,
// VX_BUDGET or VX_NO_MEMORY. The user's address is never dereferenced.
uint32_t space_copy_in(struct space *s, void *to, uint64_t va, size_t n);
uint32_t space_copy_out(struct space *s, uint64_t va, const void *from, size_t n);

// One step of mem_resize: *done when the new size holds and, for a shrink, no
// mapping or frame is left past it. VX_BUSY while another is resizing. The
// caller has m pinned and calls until done.
uint32_t space_resize(struct memory *m, uint64_t pages, struct resize *r, bool *done,
                      uint64_t *old_pages);

// Its caller is gone: what is left of the resize goes on this core's reclaim
// queue, and another resize waits for it.
void space_resize_abort(struct memory *m, struct resize *r);

// Reap: closes the space and removes one step of mappings. True when empty.
bool space_close(struct space *s);
void space_destroy(struct space *s); // the page table, once no core runs it

void space_reset(void);
