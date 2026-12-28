// SPDX-License-Identifier: BSD-2-Clause
// What the portable kernel and an arch share about running cores.
#pragma once
#include <handoff/bootinfo.h>
#include <kbase/thread.h>

#define KERNEL_STACK_PAGES 4

// Sets this core's own data, so that machine_core works. The first thing a core
// does.
void machine_cpu_init(unsigned index);
// The interrupt controller, timer and FP of this core, once the kernel's tables
// are in place. `stack` is the top of the stack traps enter on.
void machine_core_start(const struct bootinfo *info, unsigned index, uint64_t stack);
// Starts core `index` on the stack; it calls kernel_secondary. False if it did
// not come.
bool machine_core_boot(const struct bootinfo *info, unsigned index, uint64_t stack);
// Device pages the interrupt controller needs mapped.
bool machine_map_devices(const struct bootinfo *info, bool (*map)(uint64_t pa, uint64_t size));
// Leaves the current stack for this core's and calls kernel_run.
[[noreturn]] void machine_start_running(uint64_t stack);
// Enters user mode with the thread's registers.
[[noreturn]] void machine_enter(struct thread *t);
// Waits for an interrupt with interrupts masked, and handles it.
void machine_idle(void);
void machine_user_setup(struct thread *t);

// Called on every way in from user mode, before the work.
void kernel_entered(void);

// The loop of a core: pick a thread and enter it, or idle.
[[noreturn]] void kernel_run(void);
[[noreturn]] void kernel_secondary(unsigned index);
