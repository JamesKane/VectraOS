// SPDX-License-Identifier: BSD-2-Clause
// The portability seam (kernel §2.7): what the portable core asks of an arch or
// of the host. The core has no inline assembly and names no device.
#pragma once
#include <handoff/bootinfo.h>
#include <kbase/machine.h>
#include <stddef.h>
#include <stdint.h>

void machine_console_init(const struct bootinfo *info);
void machine_console_write(const char *text, size_t n);
// Stops the machine: powers it off, or parks the core if it cannot.
[[noreturn]] void machine_off(void);
// Whether machine_off can cut the power.
bool machine_can_off(void);

// ---- the kernel's own tables (M01-3 §2.1) ----

// A leaf of the kernel half: a page, or a block of the level above (2 MiB).
uint64_t machine_kernel_leaf(uint64_t pa, unsigned access, enum pt_type type, bool block);
bool machine_pte_is_block(uint64_t pte);
// Where the direct map begins.
uint64_t machine_direct_base(void);
// Runs on the new kernel tables from here on; nothing is left mapped below.
void machine_kernel_tables(uint64_t root);
// Address-space ids the machine tags translations with, the empty one included.
uint32_t machine_asids(void);
// Words from the processor's own random source; false if it has none.
bool machine_random(uint64_t *out);
// Every other core stops, those in the kernel at their next wait. For a panic.
void machine_stop_others(void);
// Whether this core has been told to stop; then it parks.
void machine_park_if_stopped(void);
// For the walk of the kernel's own tables: may user mode use this entry?
bool machine_pte_user_reachable(uint64_t pte);
// 1 cntvct, 2 TSC (kernel §3.9).
uint64_t machine_counter_kind(void);
[[noreturn]] void machine_reset(void);
[[noreturn]] void machine_halt(void);
// As machine_halt, for a core that lost a panic to another: what it holds of the
// panic path is given up, so that the other can still fault and reset.
[[noreturn]] void machine_halt_in_panic(void);
// To memory, so that it is there after a reset.
void machine_clean(const void *p, size_t n);
// The hardware watchdog, if there is one: true if it is armed, and a refresh.
bool machine_watchdog_present(void);
void machine_watchdog_refresh(void);
