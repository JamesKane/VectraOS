// SPDX-License-Identifier: BSD-2-Clause
// The SBSA generic watchdog's control frame (GTDT; platform §4.5), which the
// boot stage arms and the kernel then restarts by writing the offset.
#pragma once
#include <stdint.h>

#define WATCHDOG_WCS 0x0 // control and status
#define WATCHDOG_WOR 0x8 // the offset: one stage's ticks; writing it restarts
#define WATCHDOG_WCS_ENABLE UINT32_C(1)

// One stage in counter ticks: 15 s, or what the 32-bit offset holds (4.29 s at
// the Sky1's 1 GHz). The machine is reset after two.
static inline uint32_t watchdog_stage_ticks(uint64_t counter_hz)
{
    return counter_hz > UINT32_MAX / 15 ? UINT32_MAX : (uint32_t)(counter_hz * 15);
}
