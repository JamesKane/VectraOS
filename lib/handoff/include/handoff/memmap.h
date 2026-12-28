// SPDX-License-Identifier: BSD-2-Clause
// Pure rules of the boot stage: the memory map and where the kernel goes.
#pragma once
#include <handoff/bootinfo.h>

struct memmap {
    struct memory_range *range;
    uint32_t count, capacity;
    bool overflow;
};

// Records [base, base+size) as kind. Later calls override earlier ones where
// they overlap; the map stays sorted, non-overlapping and merged.
void memmap_set(struct memmap *m, uint64_t base, uint64_t size, enum memory_kind kind);

enum placement_arch {
    PLACE_ARM64,
    PLACE_AMD64,
};

// The kernel region's base for this map (platform §4.1), or 0 if none fits:
// the lowest at or above 4 GiB and under 128 GiB, else the highest below within
// the arch's low window; 2 MiB aligned and within one GiB.
uint64_t memmap_place(const struct memmap *m, enum placement_arch arch, uint64_t size);
