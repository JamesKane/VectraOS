// SPDX-License-Identifier: BSD-2-Clause
// Counter (M02-1 §4.5): a value that only rises and a status set once, in a
// page its waiters may map. It ends at refs 0; the last handle with SIGNAL
// going makes its status `gone`.
#pragma once
#include <kbase/memory.h>
#include <kbase/source.h>
#include <kbase/timeline.h>

#define COUNTER_WAKES 32 // waiters looked at inline, and in each step of a walk

struct counter {
    struct object object;
    struct lock lock;           // rank 50
    struct timeline line;       // under the lock
    struct work_node walk;      // queued by whoever sets line.walking; holds a pin
    struct watchers watchers;   // under the lock
    struct memory *page;        // held
    struct counter_page *words; // the page's, through the direct map
    _Atomic uint32_t signalers; // handles with SIGNAL, staged ones included
};

void counter_register(void);
// With one ref. VX_OK, VX_BUDGET or VX_NO_MEMORY.
uint32_t counter_new(struct account *payer, uint64_t value, struct counter **out);
// VX_OK, VX_BUSY (timeline_post) or VX_REVOKED. The caller has c pinned and
// holds no lock of rank 50 or above.
uint32_t counter_signal(struct counter *c, uint64_t value, uint64_t status);
// VX_OK with the value and status once the value is at least threshold or the
// status is set, else blocks: a status of wait_check, VX_REVOKED or
// WAIT_BLOCKED. c is pinned.
uint32_t counter_wait(struct counter *c, uint64_t threshold, uint64_t deadline, uint64_t leeway,
                      uint64_t *value, uint64_t *status);
