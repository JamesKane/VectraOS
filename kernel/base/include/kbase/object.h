// SPDX-License-Identifier: BSD-2-Clause
// Kernel objects: pools, lifetimes and the work their ends queue (M01-2 §2.1,
// §4.3).
#pragma once
#include <abi/abi.h>
#include <kbase/account.h>
#include <kbase/lifetime.h>

struct object {
    struct lifetime life;
    uint16_t kind, reserved;
    uint32_t index; // in its kind's pool
    struct account *payer;
    struct object *next_job; // one queue at a time
};

// What one step of an object's queued work came to.
enum job_result {
    JOB_AGAIN,     // more to do: it keeps its place at the head
    JOB_RECLAIM,   // the part others wait on is done: the rest is reclaim work
    JOB_DESTROYED, // the destructor has finished: its pin goes
    JOB_PARKED,    // not queued again; another party will queue it
};

enum job_queue : uint8_t {
    QUEUE_NOTIFY,
    QUEUE_RECLAIM,
};

struct kind_ops {
    uint32_t size; // of the whole object, header first
    enum job_queue queue;
    enum job_result (*step)(struct object *);
    // An entry naming the object was put into or taken from owner's table.
    void (*entry)(struct object *, struct object *owner, uint32_t rights, int delta);
};

void object_register(uint16_t kind, const struct kind_ops *ops);

// A zeroed object with one ref, charged to payer: VX_OK, VX_BUDGET or
// VX_NO_MEMORY. It is not yet findable.
uint32_t object_new(uint16_t kind, struct account *payer, struct object **out);

// A reference that keeps nothing alive.
struct weak {
    uint32_t index, generation;
    uint16_t kind;
};

struct weak object_weak(struct object *o);
// The slot, without a pin: for a holder of a ref, which keeps it.
struct object *object_at(struct weak w);
// The object pinned, or null if it has ended or its slot moved on.
struct object *object_pin(struct weak w);
void object_unpin(struct object *o);
[[nodiscard]] bool object_hold(struct object *o);
void object_drop(struct object *o);
// For an object that failed part way through being made: its slot goes without a
// destructor. It holds nothing.
void object_end_unpublished(struct object *o);
// Ends it: it answers VX_REVOKED and its destructor runs, once.
void object_end(struct object *o);
// Puts the object's job on this core's queue (the domain's reap job).
void object_queue(struct object *o, enum job_queue queue);

const struct kind_ops *object_ops(uint16_t kind);

// Runs at most `steps` notify steps, then at most `reclaim` reclaim steps, of
// this core's queues. True while either queue holds work.
bool object_work(unsigned steps, unsigned reclaim);

// Forgets every pool, when the frames are about to be reinitialised (tests).
void object_reset(void);
