// SPDX-License-Identifier: BSD-2-Clause
// Kernel trace (kernel §3.8): an OVERWRITE ring for each core, written by that
// core, with a mask over the kinds of event. Off costs a load and a branch.
#pragma once
#include <ring/ring.h>
#include <stdatomic.h>
#include <trace/record.h>

struct account;
struct memory;

extern _Atomic uint32_t trace_mask; // bit per kind

// Makes the rings of `cores` cores that are not yet made. VX_OK or
// VX_NO_MEMORY.
uint32_t trace_ensure(unsigned cores);
// The rings of `cores` cores as one read-only memory, core after core, each the
// same size; those not yet made are made now. VX_OK, VX_NO_MEMORY or
// VX_BUDGET.
uint32_t trace_share(struct account *payer, unsigned cores, struct memory **out);
// A core's ring, over zeroed memory of trace_bytes().
size_t trace_bytes(void);
bool trace_init(unsigned core, void *memory);
void trace_write(uint16_t kind, uint64_t tid, uint64_t a, uint64_t b);
// The last records of a core, oldest first, at most `max`.
size_t trace_read(unsigned core, struct trace_record *out, size_t max);

static inline void trace_event(uint16_t kind, uint64_t tid, uint64_t a, uint64_t b)
{
    if (atomic_load_explicit(&trace_mask, memory_order_relaxed) & 1u << kind)
        trace_write(kind, tid, a, b);
}
