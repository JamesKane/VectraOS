// SPDX-License-Identifier: BSD-2-Clause
// Panic: one panicker, one record, then reset or halt (kernel §4.5).
#pragma once
#include <handoff/bootinfo.h>
#include <kernel/machine.h>

// Whether a panic resets: a trial boot always, another with panic.reset=1. Then
// shows the record a previous boot left, and marks it shown. True if it did.
bool panic_init(const struct bootinfo *info, bool reset);
// From here a panic resets: for a boot that nothing has confirmed.
void panic_resets(void);
// Takes the machine for a warm boot: the other cores stopped, the quiesce list
// replayed, the IOMMU units off, and the jump. There is no way back: anything
// that goes wrong from here resets. Nothing is called that takes a lock.
[[noreturn]] void panic_warm(const struct warm_jump *j);
// The range holding the record.
uint64_t panic_range(const struct bootinfo *info);
