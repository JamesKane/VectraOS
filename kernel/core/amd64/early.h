// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stdint.h>

#define DIRECT_BASE UINT64_C(0xFFFF800000000000)

// Loads the descriptor tables. Every exception panics.
void early_traps(void);

uint64_t early_root(void);
