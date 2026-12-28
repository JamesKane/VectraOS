// SPDX-License-Identifier: BSD-2-Clause
// What a Wait_Set can watch (M02-1 §4.6). A source keeps a struct watchers
// under its own lock and registers these for its pool kind; the lock ranks
// below the wait set's (60): 50, or 55 for a call.
//
// The source calls source_changed under its lock after every change that can
// alter a level, and source_end from its destructor.
#pragma once
#include <kbase/list.h>
#include <kbase/lock.h>
#include <kbase/object.h>

struct watchers {
    struct list_node list; // of registrations
    uint32_t count;        // at most VX_SETS_PER_SOURCE
};

#define VX_SETS_PER_SOURCE 8

struct source_ops {
    struct lock *(*lock)(struct object *o);
    struct watchers *(*watchers)(struct object *o);
    // The condition as a registration sees it, 0 for not ready. Under the lock.
    uint64_t (*level)(struct object *o, uint64_t mask, uint64_t threshold);
};

static inline void watchers_init(struct watchers *w)
{
    list_init(&w->list);
    w->count = 0;
}

void source_register(uint16_t kind, const struct source_ops *ops);
// Null for a kind that cannot be watched.
const struct source_ops *source_of(uint16_t kind);
void source_changed(struct object *o); // o's lock held
// No lock held: every set is told the source is gone, and its pin on o dropped.
void source_end(struct object *o);
