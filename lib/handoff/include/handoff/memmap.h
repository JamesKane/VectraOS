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

// Reserves what of [base, base+size), in whole pages, the map has as memory:
// for a frame buffer in RAM. What it calls MMIO or does not list stays so: a
// buffer in a device's BAR is that device's.
void memmap_reserve_memory(struct memmap *m, uint64_t base, uint64_t size);

// Marks unusable whatever of the map's memory is at or past limit: the Sky1
// has 2 GiB at 512 GiB. What is reserved or MMIO stays so.
void memmap_leave_out(struct memmap *m, uint64_t limit);

enum placement_arch {
    PLACE_ARM64,
    PLACE_AMD64,
};

// The kernel region's base for this map (platform §4.1), or 0 if none fits:
// the lowest at or above 4 GiB and under 128 GiB, else the highest below within
// the arch's low window; 2 MiB aligned and within one GiB.
uint64_t memmap_place(const struct memmap *m, enum placement_arch arch, uint64_t size);
