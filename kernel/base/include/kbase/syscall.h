// SPDX-License-Identifier: BSD-2-Clause
// The system calls (M01-1): the common checks from the interface's table, then
// the operation.
#pragma once
#include <stddef.h>
#include <kbase/sched.h>

// Registers the kinds and tables of the objects threads wait on (M2), after
// thread_register.
void sync_register(void);

// The current thread's registers hold a call. Its results are written there, or
// its program counter backed up so that it runs again.
void syscall(void);
// The current thread faulted at va wanting `access` (one VX_MAP_*), or did
// something that is no page fault (access 0). Ends its domain unless the fault
// is mended.
void thread_fault(uint64_t va, unsigned access, uint64_t pc);
// Said when a fault ends a domain at once: none was there to take it.
extern void (*fault_report)(uint64_t thread, uint32_t kind, uint64_t va, uint64_t pc);

// Told each line a program logs, after it is in the ring; null but in a boot
// that provokes a panic by one (test.panic=driven).
extern void (*syscall_logged)(const char *text, size_t length);
