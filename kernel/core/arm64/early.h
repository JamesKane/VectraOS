// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stdint.h>

// The fixed parts of the high half (M01-3 §2.1).
#define DIRECT_BASE UINT64_C(0xFFFFFF8000000000)

uint64_t early_identity(void);
