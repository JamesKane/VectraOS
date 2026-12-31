// SPDX-License-Identifier: BSD-2-Clause
// A domain's address space: mapping records in an ordered tree and the page
// table that follows them (M01-3 §2.3, §4). Each leaf entry's access is within
// its record's, and a writable entry is never executable.
#pragma once
#include <kbase/lock.h>
#include <kbase/memory.h>
#include <kbase/pager.h>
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
    // I/O ports (ports.c), under the lock.
    struct ioports *io;           // null with none yet
    struct list_node port_grants; // struct grant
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
    FAULT_PAGER,      // kind 4: the pager failed the page, or has ended
    FAULT_BLOCKED,    // asleep on the memory: the instruction runs again
};

// access is one VX_MAP_*.
enum fault_result space_fault(struct space *s, uint64_t va, unsigned access);

// The kernel's copies to and from user memory: VX_OK, VX_INVALID,
// VX_BUDGET or VX_NO_MEMORY. The user's address is never dereferenced. On the
// current thread's own space they, and space_prepare, space_key and space_pin,
// may answer WAIT_BLOCKED: the thread sleeps on a hole or a busy page and its
// call runs again from the start.
uint32_t space_copy_in(struct space *s, void *to, uint64_t va, size_t n);
uint32_t space_copy_out(struct space *s, uint64_t va, const void *from, size_t n);

// VX_OK if [va, va + n) is mapped writable in memory a call buffer may be in
// and its pages are present: VX_INVALID, VX_BUDGET or VX_NO_MEMORY if not.
// Nothing keeps it so: an output that must not be lost is pinned.
uint32_t space_prepare(struct space *s, uint64_t va, size_t n);
// Resolves and pins an output of at most a page of bytes, before the operation
// consumes anything. What is then written through the pins cannot fail.
uint32_t space_pin(struct space *s, uint64_t va, size_t n, struct user_pins *p);
void space_pins_write(const struct user_pins *p, size_t at, const void *from, size_t n);
void space_unpin(struct user_pins *p); // nothing for pins never made

// An address wait's key: the memory and the byte offset in it.
struct space_key {
    struct weak memory;
    uint64_t offset;
};

// The key of the 4-byte word at va, which is aligned and mapped writable; with
// `fill` its page is made present. VX_OK, VX_INVALID, VX_BUDGET or
// VX_NO_MEMORY.
uint32_t space_key(struct space *s, uint64_t va, bool fill, struct space_key *key);
// Under a lock of lower rank: reads the word if va still gives the key and its
// page is there, and pins the memory for the caller.
bool space_key_word(struct space *s, uint64_t va, const struct space_key *key, uint32_t *word,
                    struct object **memory);

// One step of mem_resize: *done when the new size holds and, for a shrink, no
// mapping or frame is left past it. VX_BUSY while the memory is supplied, and
// WAIT_BLOCKED while another operation has it. The caller has m pinned and
// calls until done.
uint32_t space_resize(struct memory *m, uint64_t pages, struct resize *r, bool *done,
                      uint64_t *old_pages);

// One step of a walk of m's mappings over its pages [lo, hi): their entries are
// removed (`strip`) or write-protected, and flushed. True when the walk is over.
bool space_walk(struct memory *m, struct walk *w, uint64_t lo, uint64_t hi, bool strip);
void space_walk_abort(struct memory *m, struct walk *w);

// Its caller is gone: what is left of the resize goes on this core's reclaim
// queue, and another resize waits for it.
void space_resize_abort(struct memory *m, struct resize *r);

// Reap: closes the space and removes one step of mappings. True when empty.
bool space_close(struct space *s);
// One step of freeing the page table, once no core runs it. True when it is
// gone.
bool space_destroy(struct space *s);

void space_reset(void);
