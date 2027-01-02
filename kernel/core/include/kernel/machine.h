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
// `test.reset2`: machine_reset first asks for a reset that keeps memory, where
// firmware has one (PSCI SYSTEM_RESET2), so that a panic record may survive.
void machine_reset_keeps_memory(void);
[[noreturn]] void machine_halt(void);
// As machine_halt, for a core that lost a panic to another: what it holds of the
// panic path is given up, so that the other can still fault and reset.
[[noreturn]] void machine_halt_in_panic(void);
// To memory, so that it is there after a reset.
void machine_clean(const void *p, size_t n);
// ---- warm boot (kernel §4.5, §6) ----

// A loaded kernel waiting to be entered: the first `length` bytes of the kernel
// region are at `from`, the rest of it up to the panic record is zeroed, and the
// boot core jumps to `entry` with `info`. All physical.
struct warm_jump {
    uint64_t from, length, region, entry, info;
    uint64_t code, root; // the arch's: the copying code, and tables it runs on
    uint64_t frames[16]; // what the arch took
    uint32_t n_frames;
};

// Allocates what the jump itself needs; the fields above `code` are set. False
// without memory. release gives it back, if the jump is not made.
bool machine_warm_prepare(struct warm_jump *j, const struct bootinfo *info);
void machine_warm_release(struct warm_jump *j);
// Memory no later kernel may be given, which hardware may go on using. Returns
// how many spans there are.
// Every other core stops, and the boot core is held to make the jump.
void machine_warm_stop(void);
// With them stopped: every IOMMU unit off. False if one would not.
bool machine_iommu_stop(void);
// What the next kernel is to be told is kept, *n records (M04-2 §4.8).
const struct boot_kept *machine_iommu_kept(uint32_t *n);
// From the core that stopped the others: the interrupt controller down, the
// other cores off, and the jump. Resets the machine if a core does not answer.
[[noreturn]] void machine_warm_jump(const struct warm_jump *j);
// The hardware watchdog, if there is one: true if it is armed, and a refresh.
bool machine_watchdog_present(void);
void machine_watchdog_refresh(void);
