// SPDX-License-Identifier: BSD-2-Clause
#pragma once
#include <stdint.h>

// A reference to an object that keeps nothing alive (M01-2 §2.1).
struct weak {
    uint32_t index, generation;
    uint16_t kind;
};
