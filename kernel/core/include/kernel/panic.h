// SPDX-License-Identifier: BSD-2-Clause
// Panic: one panicker, one record, then reset or halt (kernel §4.5).
#pragma once
#include <handoff/bootinfo.h>

// Whether a panic resets: a trial boot always, another with panic.reset=1. Then
// shows the record a previous boot left, and marks it shown. True if it did.
bool panic_init(const struct bootinfo *info, bool reset);
// The range holding the record.
uint64_t panic_range(const struct bootinfo *info);
