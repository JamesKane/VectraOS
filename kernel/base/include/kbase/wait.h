// SPDX-License-Identifier: BSD-2-Clause
// Blocking (M01-4 §4.2, M02-1 §4.5), over the wait word of kbase/waitword.h.
//
// A wait is armed by the current thread under its source's lock, the lock every
// change to the condition holds while it looks for waiters. Whoever ends the
// wait claims the word first; the winner unlinks it, writes the outcome and
// makes the thread ready. After thread_block a system call returns WAIT_BLOCKED
// and touches neither the thread's registers nor its op again.
#pragma once
#include <kbase/list.h>
#include <kbase/lock.h>
#include <kbase/object.h>
#include <kbase/waitword.h>

struct thread;

// Statuses between an operation and the common entry only.
#define WAIT_BLOCKED UINT32_MAX       // the thread blocked: write nothing
#define WAIT_RESTART (UINT32_MAX - 1) // run the instruction again

enum wait_outcome : uint8_t {
    OUTCOME_RESULT, // the winner writes the status and result[] into the registers
    // The winner backs the program counter up; the thread completes the call on
    // re-entry, from thread->op. Set op.number, op.arg and op.waiting first.
    OUTCOME_REWIND,
    OUTCOME_NONE, // fault and pager waits
};

// In the thread. The fields from `lock` to `resumed` are wait.c's.
struct thread_wait {
    struct wait_link link; // on the source's list
    struct lock *lock;     // the source's
    struct object *source; // pinned, or null
    bool linked;           // under `lock`; only the winner clears it
    bool resumed;          // woken and not yet run
    enum wait_outcome outcome;
    uint64_t result[2];
    // An address wait's.
    struct weak memory;
    uint64_t offset, arrival, owner;
};

struct wait_args {
    struct list_node *list; // the source's waiters, or null
    struct lock *lock;      // held; thread_block releases it
    struct object *source;  // the wait pins it; or null
    uint64_t deadline, leeway;
    enum wait_outcome outcome;
    bool cancellable;
    uint64_t *serial; // if not null, of the wait armed: written before the unlock
};

// Before arming, under the source's lock, once the condition has been found not
// to hold: VX_OK to block, else VX_WOULD_BLOCK (a poll), VX_TIMED_OUT (the
// deadline has passed) or VX_CANCELED (the mark, now consumed).
uint32_t wait_check(uint64_t deadline, bool cancellable);
// The current thread blocks.
void thread_block(const struct wait_args *a);

// The source's lock held and the wait found linked. Claims it and wakes the
// thread with `why` (WAIT_EVENT or WAIT_SOURCE_ENDED) and the results. False if
// another has claimed it; then the source takes and changes nothing for it.
bool wait_wake(struct thread *t, enum wait_reason why, uint64_t r0, uint64_t r1);
// The two halves, for a source that has work to do between them (a call).
bool wait_claim_thread(struct thread *t, enum wait_reason why);
void wait_finish(struct thread *t, bool held); // held: the source's lock is
// As wait_claim_thread, but only of the wait with this serial.
bool wait_claim_serial(struct thread *t, uint64_t serial, enum wait_reason why);

// The thread whose wait a list node is; the node is not a cursor.
struct thread *wait_thread(struct list_node *node);
// A source that ends, its lock held: wakes up to `step` of its waiters with
// VX_REVOKED. True if waiters remain: call again after releasing the lock.
bool wait_end_list(struct list_node *list, unsigned step);
// True if a wait on the list has not been claimed. The source's lock held.
bool wait_list_armed(const struct list_node *list);

// The status a wait's reason stands for.
uint32_t wait_status(enum wait_reason why);
// On the thread's own core as it is about to run again after a wait.
void wait_resumed(struct thread *t);
// thread_cancel: marks, and ends a cancellable wait; or with `clear` unmarks.
void thread_cancel(struct thread *t, bool clear);
