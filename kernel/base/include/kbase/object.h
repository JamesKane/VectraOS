// SPDX-License-Identifier: BSD-2-Clause
// Kernel objects: pools, lifetimes and the work their ends queue (M01-2 §2.1,
// §4.3).
#pragma once
#include <abi/abi.h>
#include <kbase/account.h>
#include <kbase/lifetime.h>
#include <kbase/weak.h>

enum job_result : uint8_t;

// Kinds with objects of their own that no handle names, after the ABI's.
enum {
    KIND_PORTS = VX_KIND_COUNT, // a grant of I/O ports
    KIND_COUNT,
};

// What the work queues link (M02-1 §2.1): on one queue at a time.
struct work_node {
    struct work_node *next;
    enum job_result (*step)(struct work_node *);
};

struct object {
    struct lifetime life;
    uint16_t kind, reserved;
    uint32_t index; // in its kind's pool
    union {
        struct account *payer;
        struct object *next_free; // of a free slot
    };
    struct work_node job; // the destructor's, and the kind's other steps
};

// What one step of queued work came to.
enum job_result : uint8_t {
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
    void (*entry)(struct object *, struct object *owner, uint16_t entry_kind, uint32_t rights,
                  int delta);
};

void object_register(uint16_t kind, const struct kind_ops *ops);

// A zeroed object with one ref, charged to payer: VX_OK, VX_BUDGET or
// VX_NO_MEMORY. It is not yet findable.
uint32_t object_new(uint16_t kind, struct account *payer, struct object **out);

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
// Puts a node on this core's queue. A step that has let another party queue the
// node again answers JOB_PARKED.
void work_queue(struct work_node *n, enum job_queue queue);
// Puts the object's job on this core's queue (the domain's reap job).
void object_queue(struct object *o, enum job_queue queue);

const struct kind_ops *object_ops(uint16_t kind);

// Runs at most `steps` notify steps, then at most `reclaim` reclaim steps, of
// this core's queues. True while either queue holds work.
bool object_work(unsigned steps, unsigned reclaim);

// Forgets every pool, when the frames are about to be reinitialised (tests).
void object_reset(void);
