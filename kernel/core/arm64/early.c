// SPDX-License-Identifier: BSD-2-Clause
// The first translation tables, made with the MMU off: an identity map to
// survive switching it on, a direct map, and the kernel region at its link
// address, in blocks. The memory system replaces them with exact ones.
#include <handoff/bootinfo.h>

#include "early.h"

#define GIB (UINT64_C(1) << 30)

#define BLOCK UINT64_C(1)
#define TABLE UINT64_C(3)
#define AF (UINT64_C(1) << 10)
#define SHARED (UINT64_C(3) << 8)
#define ATTR(n) (UINT64_C(n) << 2)
#define PXN (UINT64_C(1) << 53)
#define UXN (UINT64_C(1) << 54)

static alignas(4096) uint64_t identity[512], high[512], kernel_blocks[512];

// The direct map ends where the kernel region begins.
static_assert(DIRECT_BASE + DIRECT_REACH_ARM64 == KERNEL_BASE_ARM64);

struct tables {
    uint64_t ttbr0, ttbr1;
};

struct tables early_tables(const struct bootinfo *info);
void early_mmu_registers(void);

// Is any of the GiB memory the firmware listed as RAM?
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

struct tables early_tables(const struct bootinfo *info)
{
    for (uint64_t i = 0; i < 256; i++) {
        bool memory = has_memory(info, i);
        uint64_t at = i * GIB;
        uint64_t common = BLOCK | AF | UXN;
        identity[i] = at | common | (memory ? ATTR(0) | SHARED : ATTR(1) | PXN);
        high[i] = at | common | PXN | (memory ? ATTR(0) | SHARED : ATTR(1));
    }
    // The kernel region, at KERNEL_BASE: entry 256 of the high half.
    for (uint64_t i = 0; i < KERNEL_REGION_SIZE >> 21; i++)
        kernel_blocks[i] = (info->kernel_region + (i << 21)) | BLOCK | AF | SHARED | ATTR(0) | UXN;
    high[256] = (uint64_t)kernel_blocks | TABLE;
    return (struct tables){(uint64_t)identity, (uint64_t)high};
}

// The identity map a started core crosses on.
uint64_t early_identity(void)
{
    return (uint64_t)identity;
}

void early_mmu_registers(void)
{
    uint64_t features;
    __asm__ volatile("mrs %0, id_aa64mmfr0_el1" : "=r"(features));
    uint64_t range = features & 15;
    if (range > 5)
        range = 5;
    // Attribute 0 normal write-back, 1 device, 2 normal uncached.
    uint64_t mair = 0x4400ff;
    // 39-bit halves, 4 KiB granules, inner and outer write-back, inner shareable.
    uint64_t tcr = 25 | 1u << 8 | 1u << 10 | 3u << 12 | 25u << 16 | 1u << 24 | 1u << 26 | 3u << 28 |
                   UINT64_C(2) << 30 | range << 32;
    // 16-bit address-space ids where the core has them.
    if ((features >> 4 & 15) == 2)
        tcr |= UINT64_C(1) << 36;
    __asm__ volatile("msr mair_el1, %0\n\tmsr tcr_el1, %1\n\tisb" : : "r"(mair), "r"(tcr));
}
