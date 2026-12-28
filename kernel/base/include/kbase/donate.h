// SPDX-License-Identifier: BSD-2-Clause
// Priority donation (M01-4 §4.5), under one machine-wide lock (rank 68).
#pragma once
#include <stdint.h>

struct thread;

#define DONATION_CHAIN 8
#define DETACH_STEP 64

// The donor, which donates to nobody, donates to the holder until donate_end.
// A holder that is ending, or the donor itself, takes nothing.
void donate_begin(struct thread *donor, struct thread *holder);
void donate_end(struct thread *donor); // nothing if it donates to nobody
// The priority of t's own context has changed.
void donate_base(struct thread *t, uint8_t base);
// t ends: it donates no more and takes no donor, and those it has are detached,
// the rest from the notify queue.
void donate_retire(struct thread *t);
void donate_thread_init(struct thread *t, uint8_t base);
