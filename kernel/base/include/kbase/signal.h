// SPDX-License-Identifier: BSD-2-Clause
// Signal and Doorbell (M02-1 §4.5).
#pragma once
#include <kbase/raise.h>
#include <kbase/source.h>

#define SIGNAL_WAKES 32 // waiters looked at inline, and in each step of a walk

struct signal {
    struct object object;
    struct lock lock;         // rank 50
    struct raise raise;       // under the lock
    struct work_node walk;    // queued by whoever sets raise.walking; holds a pin
    struct watchers watchers; // under the lock
};

struct doorbell {
    struct object object;
    struct signal *signal; // held
    uint64_t ring, gone;
};

void signal_register(void);
// With one ref.
uint32_t signal_new(struct account *payer, struct signal **out);
// The caller has s pinned or holds it, and holds no lock of rank 50 or above.
void signal_raise(struct signal *s, uint64_t bits);
// The current thread takes the mask's set bits, or blocks: VX_OK with *got,
// a status of wait_check, VX_REVOKED or WAIT_BLOCKED. s is pinned.
uint32_t signal_wait(struct signal *s, uint64_t mask, uint64_t deadline, uint64_t leeway,
                     uint64_t *got);
// A doorbell with one ref, on a signal the caller has pinned.
uint32_t doorbell_new(struct account *payer, struct signal *s, uint64_t ring, uint64_t gone,
                      struct doorbell **out);
