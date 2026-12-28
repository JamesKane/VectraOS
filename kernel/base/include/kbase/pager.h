// SPDX-License-Identifier: BSD-2-Clause
// Waiting on a memory, page requests and the pager operations (M01-3 §2.2,
// §4.4).
#pragma once
#include <kbase/memory.h>

struct space;
struct thread;
struct op;

// Not statuses of the interface, between a resolve and its caller.
#define MEMORY_FAILED (UINT32_MAX - 2) // a failed page, or a hole whose pager is gone

// Whether a resolve may block the current thread, and how it goes on after.
enum page_wait : uint8_t {
    PAGE_NO_WAIT, // another domain's space: a hole or a busy page is VX_INVALID
    PAGE_CALL,    // a system call: it runs again from the start
    PAGE_FAULT,   // a fault: the instruction runs again
};

// Under m->lock, n within the size. A present frame for page n, for reading or
// writing: VX_OK, VX_BUDGET, VX_NO_MEMORY, MEMORY_FAILED or VX_INVALID with the
// lock held, or WAIT_BLOCKED with it released and the thread asleep on the busy
// page or on a request to the pager. A write marks a paged page dirty.
uint32_t memory_resolve(struct memory *m, uint64_t n, bool write, enum page_wait how, uint64_t *pa);

// Under m->lock: whether a leaf entry for page n may be writable.
bool memory_entry_writable(struct memory *m, uint64_t n);

// Makes the current thread the memory's operator for `op`, or VX_BUSY for a
// resize while it is supplied, or WAIT_BLOCKED. No lock held.
uint32_t memory_claim(struct memory *m, uint32_t op, enum page_wait how);
// Under m->lock: the operator lets go and whoever waited runs again.
void memory_unclaim(struct memory *m);

void pager_init(struct memory *m);
// Forgets every request record, when the frames are reinitialised (tests).
void pager_reset(void);
// Under m->lock: the request at *slot is no longer wanted. pager_reap after.
void pager_cut(struct memory *m, uint64_t *slot);
// Under m->lock: wakes every waiter on a busy page or the operator, a step now
// and the rest from the reclaim queue.
void pager_wake_all(struct memory *m);
bool pager_waking(const struct memory *m); // under m->lock
// No lock held: takes back the requests that were cut.
void pager_reap(struct memory *m);
// The thread's wait on a request is over for good: a request nobody else waits
// for is withdrawn.
void pager_abandon(struct thread *t);

// One step of mem_supply, mem_dirty, mem_evict or mem_fail, kept in t->op: the
// memory is claimed and op->memory is held. *done when the range is finished.
uint32_t pager_step(struct thread *t, bool *done);
// What a step that did not finish holds, but for the refs.
void pager_op_abort(struct op *op);
