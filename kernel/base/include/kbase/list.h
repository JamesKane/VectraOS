// SPDX-License-Identifier: BSD-2-Clause
// Intrusive circular lists, and the link of a wait queue.
#pragma once
#include <stddef.h>
#include <stdint.h>

struct list_node {
    struct list_node *next, *prev;
};

static inline void list_init(struct list_node *head)
{
    head->next = head->prev = head;
}

static inline bool list_empty(const struct list_node *head)
{
    return head->next == head;
}

// Before `at`: at the tail, if `at` is the head.
static inline void list_insert_before(struct list_node *at, struct list_node *n)
{
    n->next = at;
    n->prev = at->prev;
    at->prev->next = n;
    at->prev = n;
}

static inline void list_remove(struct list_node *n)
{
    n->prev->next = n->next;
    n->next->prev = n->prev;
}

#define CONTAINER_OF(pointer, type, member)                                                        \
    ((type *)((uint8_t *)(pointer) - offsetof(type, member)))

// What a source's list of waiters holds: a blocked thread's wait, or the cursor
// of a walk that runs in steps, which other walks pass over.
struct wait_link {
    struct list_node node;
    uint64_t want; // the source's own: a signal's mask
    bool cursor;
};
