// SPDX-License-Identifier: BSD-2-Clause
// The tree of leases and each one's state (kernel §4.4), all under one lock that
// the caller holds. Apart from that it needs only the list, so the model checker
// runs it.
#pragma once
#include <abi/abi.h>
#include <kbase/list.h>
#include <stdint.h>

#define LEASE_DEPTH_MAX 8 // bounds the walk a step makes under the lock

// State only rises.
enum lease_state : uint32_t {
    LEASE_HELD,
    LEASE_QUIESCING,
    LEASE_SEVERING,
    LEASE_CLEAR,
};

struct leasenode {
    enum lease_state state;
    uint32_t depth;
    uint32_t vectors; // left to give out: its own and what came back
    uint32_t drawn;   // what its parent gets back
    struct leasenode *parent;
    // Children not yet told of a quiesce, and those that have been.
    struct list_node children, told, sibling;
    struct list_node telling; // on the queue while its children are being told
    bool queued;
    uint32_t holds; // resources of it not yet taken apart
};

static inline void leasenode_init(struct leasenode *n, uint32_t vectors)
{
    *n = (struct leasenode){.vectors = vectors, .drawn = vectors};
    list_init(&n->children);
    list_init(&n->told);
}

// Neither it nor anything above it is past held: something may be made of it.
static inline bool leasenode_live(const struct leasenode *n)
{
    for (; n; n = n->parent)
        if (n->state != LEASE_HELD)
            return false;
    return true;
}

// VX_OK, VX_REVOKED for a parent past held, or VX_LIMIT.
static inline uint32_t leasenode_derive(struct leasenode *parent, struct leasenode *child,
                                        uint32_t vectors)
{
    bool held = leasenode_live(parent);
#ifdef LEASE_MUTATE_ANY_STATE
    held = held || LEASE_MUTATE_ANY_STATE;
#endif
    if (!held)
        return VX_REVOKED;
    if (parent->depth + 1 >= LEASE_DEPTH_MAX || vectors > parent->vectors)
        return VX_LIMIT;
    leasenode_init(child, vectors);
    child->depth = parent->depth + 1;
    child->parent = parent;
    parent->vectors -= vectors;
    list_insert_before(&parent->children, &child->sibling);
    return VX_OK;
}

// Puts n on the queue of those whose children are to be told.
static inline void leasenode_queue(struct list_node *queue, struct leasenode *n)
{
    if (n->queued)
        return;
    n->queued = true;
    list_insert_before(queue, &n->telling);
}

static inline void leasenode_unqueue(struct leasenode *n)
{
    if (!n->queued)
        return;
    n->queued = false;
    list_remove(&n->telling);
}

// One step of telling a quiesce down the tree: at most one lease, *told, goes
// from held to quiescing. False when the queue is empty.
static inline bool leasenode_tell(struct list_node *queue, struct leasenode **told)
{
    *told = nullptr;
    if (list_empty(queue))
        return false;
    struct leasenode *n = CONTAINER_OF(queue->next, struct leasenode, telling);
    if (list_empty(&n->children)) {
        leasenode_unqueue(n);
        return true;
    }
    struct leasenode *c = CONTAINER_OF(n->children.next, struct leasenode, sibling);
    list_remove(&c->sibling);
    list_insert_before(&n->told, &c->sibling);
    // One already past held has told its own, or is doing so.
    if (c->state == LEASE_HELD) {
        c->state = LEASE_QUIESCING;
        leasenode_queue(queue, c);
        *told = c;
    }
    return true;
}

// Out of its parent's list and the queue, its vectors returned.
static inline void leasenode_unlink(struct leasenode *n)
{
    leasenode_unqueue(n);
    if (!n->parent)
        return;
    list_remove(&n->sibling);
    n->parent->vectors += n->drawn;
    n->parent = nullptr;
}

enum lease_step {
    LEASE_STEP_MORE,    // one descendant cleared: *cleared
    LEASE_STEP_DONE,    // n itself is clear now: *cleared is n
    LEASE_STEP_ALREADY, // it was clear before
    LEASE_STEP_HELD,    // *cleared still holds resources: end them, step again
};

// One step of severing n: the deepest first descendant is cleared, or n when it
// has none. Whoever calls until it is not MORE has seen the subtree clear, and
// several may step at once.
static inline enum lease_step leasenode_sever(struct leasenode *n, struct leasenode **cleared)
{
    *cleared = nullptr;
    if (n->state == LEASE_CLEAR)
        return LEASE_STEP_ALREADY;
    n->state = LEASE_SEVERING;
    struct leasenode *d = n;
    while (!list_empty(&d->children) || !list_empty(&d->told)) {
        struct list_node *first = list_empty(&d->children) ? d->told.next : d->children.next;
        d = CONTAINER_OF(first, struct leasenode, sibling);
        d->state = LEASE_SEVERING;
    }
    if (d->holds) {
        *cleared = d;
        return LEASE_STEP_HELD;
    }
    d->state = LEASE_CLEAR;
    leasenode_unlink(d);
    *cleared = d;
    return d == n ? LEASE_STEP_DONE : LEASE_STEP_MORE;
}
