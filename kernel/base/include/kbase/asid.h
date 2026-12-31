// SPDX-License-Identifier: BSD-2-Clause
// Address-space identifiers (M01-3 §4.5): given out in turn, and when they run
// out every core drops its translations before any is given again.
#pragma once
#include <stdatomic.h>
#include <stdint.h>

// ids 1 to count - 1; 0 is the kernel's empty root.
void asid_init(uint32_t count);
// The id of the space whose tag this is, valid until the ids next run out.
uint16_t asid_get(_Atomic uint64_t *tag);
// The id if it is still of the current generation, else 0.
uint16_t asid_current(uint64_t tag);

// What a change to the space's entries has to drop.
enum asid_flush {
    ASID_FLUSH_NONE, // it was never loaded
    ASID_FLUSH_ID,   // *id's
    ASID_FLUSH_ALL,  // its id ran out: until the flush that follows ends, cores
                     // still run it under the old one
};
enum asid_flush asid_flush_for(uint64_t tag, uint16_t *id);
