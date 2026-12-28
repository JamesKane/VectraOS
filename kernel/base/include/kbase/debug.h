// SPDX-License-Identifier: BSD-2-Clause
// A debugger's hold on a thread (M01-1 §3.4, ops 62 to 66). While the stop
// lasts the thread does not reach user mode: it is held at its way out, or
// stays blocked in whatever wait it is in. Closing the stop's handle resumes.
#pragma once
#include <kbase/lock.h>
#include <kbase/thread.h>

struct stop {
    struct object object;
    // Held over every access to the thread's registers, so that the thread is
    // not let go in the middle of one.
    struct lock lock;
    bool closed;
    _Atomic uint32_t entries;
    struct thread *thread; // held
};

#define VX_DEBUG_WORDS 32

void debug_register(void);
// Marks t and makes its stop, with one ref: VX_BUSY if another has it,
// VX_REVOKED if it has exited.
uint32_t debug_stop_new(struct account *payer, struct thread *t, struct stop **out);
// For a stop that gets no handle.
void debug_resume(struct stop *s);
// The registers, in struct vx_regs_arm64 or _amd64 (machine_regs_size). VX_OK,
// VX_BUSY until parked (for set, also while blocked), or VX_REVOKED.
uint32_t debug_get_regs(struct stop *s, void *regs);
uint32_t debug_set_regs(struct stop *s, const void *regs);
