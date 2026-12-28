// SPDX-License-Identifier: BSD-2-Clause
// Wait_Set (M02-1 §4.6): level-triggered registrations of sources.
#pragma once
#include <kbase/source.h>

#define VX_SOURCES_PER_SET 63
#define VX_EVENTS_MAX 8

struct registration;
struct space;

struct waitset {
    struct object object;
    struct lock lock;        // rank 60
    struct list_node waiter; // one armed wait at most
    uint32_t next;           // where the last wait stopped
    struct registration *reg[VX_SOURCES_PER_SET];
    uint32_t generation[VX_SOURCES_PER_SET]; // of the slot: moves when it is freed
};

void waitset_register(void);
// With one ref.
uint32_t waitset_new(struct account *payer, struct waitset **out);
// Adds or replaces the registration of a source, or with mask 0 removes it.
// Both are pinned by the caller. VX_OK, VX_REVOKED, VX_LIMIT, VX_BUDGET or
// VX_NO_MEMORY.
uint32_t waitset_watch(struct waitset *s, struct object *source, uint64_t mask, uint64_t cookie,
                       uint64_t threshold);
// Removes one registration with the cookie. True if there was one.
bool waitset_unwatch_cookie(struct waitset *s, uint64_t cookie);
// The current thread collects events into `out`, or blocks (rewound: the
// caller has set thread->op). VX_OK with *count, a status of wait_check,
// VX_BUSY, VX_INVALID, VX_REVOKED or WAIT_BLOCKED.
uint32_t waitset_wait(struct waitset *s, struct space *space, uint64_t out, uint64_t max,
                      uint64_t deadline, uint64_t leeway, uint64_t *count);
// Forgets all records (tests).
void waitset_reset(void);
