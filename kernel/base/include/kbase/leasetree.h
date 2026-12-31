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
    struct list_node children, sibling;
};

static inline void leasenode_init(struct leasenode *n, uint32_t vectors)
{
    *n = (struct leasenode){.vectors = vectors, .drawn = vectors};
    list_init(&n->children);
}

// VX_OK, VX_REVOKED for a parent past held, or VX_LIMIT.
static inline uint32_t leasenode_derive(struct leasenode *parent, struct leasenode *child,
                                        uint32_t vectors)
{
    bool held = parent->state == LEASE_HELD;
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

// Out of its parent's list, its vectors returned.
static inline void leasenode_unlink(struct leasenode *n)
{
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
    while (!list_empty(&d->children)) {
        d = CONTAINER_OF(d->children.next, struct leasenode, sibling);
        d->state = LEASE_SEVERING;
    }
    d->state = LEASE_CLEAR;
    leasenode_unlink(d);
    *cleared = d;
    return d == n ? LEASE_STEP_DONE : LEASE_STEP_MORE;
}
