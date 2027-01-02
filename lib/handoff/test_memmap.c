// SPDX-License-Identifier: BSD-2-Clause
#include <handoff/memmap.h>
#include <rt/string.h>
#include <rt/test.h>
#include <stdlib.h>

#define GIB (UINT64_C(1) << 30)
#define MIB (UINT64_C(1) << 20)

static struct memory_range ranges[64];

static struct memmap fresh(void)
{
    return (struct memmap){.range = ranges, .capacity = 64};
}

static void test_set(void)
{
    struct memmap m = fresh();
    memmap_set(&m, 0x1000, 0x1000, MEMORY_FREE);
    memmap_set(&m, 0x3000, 0x1000, MEMORY_FREE);
    memmap_set(&m, 0x2000, 0x1000, MEMORY_FREE); // joins the two
    CHECK(m.count == 1 && ranges[0].base == 0x1000 && ranges[0].size == 0x3000);
    memmap_set(&m, 0x2000, 0x1000, MEMORY_KERNEL); // splits it
    CHECK(m.count == 3 && ranges[1].kind == MEMORY_KERNEL && ranges[2].base == 0x3000);
    memmap_set(&m, 0, 0x10000, MEMORY_RESERVED);
    CHECK(m.count == 1 && ranges[0].size == 0x10000);

    // Against a page-by-page model, whatever the order of calls.
    srand(1);
    for (int round = 0; round < 2000; round++) {
        static int model[128];
        m = fresh();
        for (int i = 0; i < 128; i++)
            model[i] = -1;
        for (int k = 0; k < 12; k++) {
            int at = rand() % 120, n = 1 + rand() % 8, kind = rand() % 3;
            memmap_set(&m, (uint64_t)at * 4096, (uint64_t)n * 4096, (enum memory_kind)kind);
            for (int i = at; i < at + n; i++)
                model[i] = kind;
        }
        uint32_t r = 0;
        for (int i = 0; i < 128; i++) {
            uint64_t address = (uint64_t)i * 4096;
            while (r < m.count && ranges[r].base + ranges[r].size <= address)
                r++;
            bool covered = r < m.count && ranges[r].base <= address;
            CHECK(covered ? model[i] == (int)ranges[r].kind : model[i] == -1);
        }
        for (uint32_t i = 1; i < m.count; i++) {
            CHECK(ranges[i - 1].base + ranges[i - 1].size <= ranges[i].base);
            CHECK(ranges[i - 1].kind != ranges[i].kind ||
                  ranges[i - 1].base + ranges[i - 1].size < ranges[i].base);
        }
    }
}

static void test_place(void)
{
    struct memmap m = fresh();
    memmap_set(&m, GIB, 512 * MIB, MEMORY_FREE);
    // Below 4 GiB the highest place is taken.
    CHECK(memmap_place(&m, PLACE_ARM64, 8 * MIB) == GIB + 504 * MIB);
    memmap_set(&m, 5 * GIB + 4096, 64 * MIB, MEMORY_FREE);
    CHECK(memmap_place(&m, PLACE_ARM64, 8 * MIB) == 5 * GIB + 2 * MIB);

    // Never across a GiB boundary.
    m = fresh();
    memmap_set(&m, 8 * GIB - 4 * MIB, 16 * MIB, MEMORY_FREE);
    CHECK(memmap_place(&m, PLACE_ARM64, 8 * MIB) == 8 * GIB);
    m = fresh();
    memmap_set(&m, 2 * GIB - 12 * MIB, 16 * MIB, MEMORY_FREE);
    CHECK(memmap_place(&m, PLACE_ARM64, 8 * MIB) == 2 * GIB - 8 * MIB);

    // amd64 stays under 2 GiB when nothing is high.
    m = fresh();
    memmap_set(&m, MIB, 3 * GIB, MEMORY_FREE);
    CHECK(memmap_place(&m, PLACE_AMD64, 8 * MIB) == 2 * GIB - 8 * MIB);
    m = fresh();
    CHECK(memmap_place(&m, PLACE_AMD64, 8 * MIB) == 0);
}

static void test_reserve_memory(void)
{
    struct memmap m = fresh();
    memmap_set(&m, 0x80000000, 16 * MIB, MEMORY_FREE);
    memmap_set(&m, 0x80000000 + 16 * MIB, MIB, MEMORY_MMIO);
    // A frame buffer in memory, not page-sized, over the end into MMIO and on
    // into what nothing lists.
    memmap_reserve_memory(&m, 0x80000000 + 8 * MIB, 16 * MIB - 100);
    CHECK(m.count == 3);
    CHECK(m.range[0].kind == MEMORY_FREE && m.range[0].size == 8 * MIB);
    CHECK(m.range[1].kind == MEMORY_RESERVED && m.range[1].size == 8 * MIB);
    CHECK(m.range[2].kind == MEMORY_MMIO && m.range[2].size == MIB);
    // One in a BAR the map does not list changes nothing.
    memmap_reserve_memory(&m, 0x10000000, MIB);
    CHECK(m.count == 3);
}

static void test_leave_out(void)
{
    const uint64_t limit = DIRECT_REACH_ARM64;
    struct memmap m = fresh();
    // The Sky1's: memory below, and a bank at 512 GiB.
    memmap_set(&m, 2 * GIB, GIB, MEMORY_FREE);
    memmap_set(&m, 512 * GIB, 2 * GIB, MEMORY_FREE);
    // One across the limit, an MMIO window and a reserved range past it.
    memmap_set(&m, limit - MIB, 2 * MIB, MEMORY_FREE);
    memmap_set(&m, limit + GIB, MIB, MEMORY_MMIO);
    memmap_set(&m, limit + 2 * GIB, MIB, MEMORY_RESERVED);
    memmap_leave_out(&m, limit);
    CHECK(m.count == 6);
    CHECK(m.range[0].kind == MEMORY_FREE && m.range[0].size == GIB);
    CHECK(m.range[1].kind == MEMORY_FREE && m.range[1].base + m.range[1].size == limit);
    CHECK(m.range[2].kind == MEMORY_UNUSABLE && m.range[2].base == limit && m.range[2].size == MIB);
    CHECK(m.range[3].kind == MEMORY_MMIO && m.range[4].kind == MEMORY_RESERVED);
    CHECK(m.range[5].kind == MEMORY_UNUSABLE && m.range[5].size == 2 * GIB);
}

int main(void)
{
    test_leave_out();
    test_set();
    test_reserve_memory();
    test_place();
    return TEST_RESULT();
}
