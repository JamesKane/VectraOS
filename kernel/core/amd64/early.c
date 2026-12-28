// SPDX-License-Identifier: BSD-2-Clause
// The first translation tables: the low 4 GiB and every GiB holding memory, both
// at their own addresses and in the direct map, and the region at its link
// address, in 2 MiB pages. The memory system replaces them.
#include <handoff/bootinfo.h>

#include "early.h"

#define GIB (UINT64_C(1) << 30)
#define PRESENT_WRITE UINT64_C(3)
#define LARGE UINT64_C(0x80)
#define DIRECTORIES 64

static alignas(4096) uint64_t root[512], low[512], top[512], blocks[DIRECTORIES][512],
    kernel_blocks[512];

uint64_t early_tables(const struct bootinfo *info);

static void fill(uint64_t *directory, uint64_t gib)
{
    for (uint64_t i = 0; i < 512; i++)
        directory[i] = (gib * GIB + (i << 21)) | PRESENT_WRITE | LARGE;
    low[gib] = (uint64_t)directory | PRESENT_WRITE;
}

static bool has_memory(const struct bootinfo *info, uint64_t gib)
{
    const struct memory_range *r = (const struct memory_range *)info->ranges;
    for (uint32_t i = 0; i < info->range_count; i++) {
        if (r[i].kind == MEMORY_MMIO || r[i].kind == MEMORY_RESERVED)
            continue;
        if (r[i].base < (gib + 1) * GIB && r[i].base + r[i].size > gib * GIB)
            return true;
    }
    return false;
}

// The identity map a started core crosses on.
uint64_t early_root(void)
{
    return (uint64_t)root;
}

uint64_t early_tables(const struct bootinfo *info)
{
    unsigned used = 0;
    for (uint64_t gib = 0; gib < 512 && used < DIRECTORIES; gib++) {
        if (gib < 4 || has_memory(info, gib))
            fill(blocks[used++], gib);
    }
    for (uint64_t i = 0; i < KERNEL_REGION_SIZE >> 21; i++)
        kernel_blocks[i] = (info->kernel_region + (i << 21)) | PRESENT_WRITE | LARGE;
    top[510] = (uint64_t)kernel_blocks | PRESENT_WRITE;
    root[0] = root[256] = (uint64_t)low | PRESENT_WRITE;
    root[511] = (uint64_t)top | PRESENT_WRITE;
    return (uint64_t)root;
}
