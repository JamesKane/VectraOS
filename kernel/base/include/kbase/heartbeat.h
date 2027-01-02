// SPDX-License-Identifier: BSD-2-Clause
// The watchdog's second gate (kernel §4.5, platform §4.5): while a boot is
// unconfirmed, it is refreshed only while the supervisor's heartbeat arrives.
// Only the gate is here; the refresh and the cores' progress are the caller's.
#pragma once
#include <stdint.h>

// A heartbeat older than this is none (the supervisor sends one every 2 s).
#define HEARTBEAT_FRESH_NS UINT64_C(5000000000)
// How long an unconfirmed boot is refreshed with no heartbeat yet. The hardware
// watchdog's two stages, 8.6 s at a 1 GHz counter, then end it by about 30 s.
#define HEARTBEAT_GRACE_NS UINT64_C(21000000000)

enum heartbeat_gate {
    HEARTBEAT_OPEN,     // refresh
    HEARTBEAT_RESTORED, // refresh, and say the heartbeat is back
    HEARTBEAT_CLOSED,   // do not
    HEARTBEAT_REFUSED,  // do not, and say so: once an episode
};

// Before the first heartbeat_beat. Times are nanoseconds of one monotonic clock;
// `now` is when the kernel's uptime began.
void heartbeat_init(bool unconfirmed, uint64_t now);
// This boot is a warm one, which is never committed: it is gone at the next
// reset, so heartbeat_confirm does nothing (platform §4.2). After init, before
// the first program.
void heartbeat_warm_boot(void);
// `test.mute`: every beat is ignored, so that an unconfirmed boot expires with
// its system up. After init.
void heartbeat_mute(void);
// The operation: from any core.
void heartbeat_beat(uint64_t now);
// The boot is committed: the gate is open for good, and boot_confirmed says so.
// From any core; nothing undoes it but the next boot.
void heartbeat_confirm(void);
bool boot_confirmed(void);
// What the one caller that refreshes does now.
enum heartbeat_gate heartbeat_gate(uint64_t now);
