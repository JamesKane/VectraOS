// SPDX-License-Identifier: BSD-2-Clause
#include <handoff/warm.h>
#include <rt/string.h>
#include <rt/test.h>

#define MIB (UINT64_C(1) << 20)

static void test_note(void)
{
    alignas(8) static uint8_t image[256];
    const struct bootinfo_note note = BOOTINFO_NOTE(0x1234);
    CHECK(!bootinfo_noted(image, sizeof image, 0x1234));
    memcpy(image + 100, &note, sizeof note);
    CHECK(bootinfo_noted(image, sizeof image, 0x1234));
    CHECK(!bootinfo_noted(image, sizeof image, 0x1235));
    CHECK(!bootinfo_noted(image, 131, 0x1234)); // cut short
    CHECK(!bootinfo_noted(image, 8, 0x1234));
}

static uint32_t kind_at(const struct memmap *m, uint64_t at)
{
    for (uint32_t i = 0; i < m->count; i++) {
        if (at >= m->range[i].base && at - m->range[i].base < m->range[i].size)
            return m->range[i].kind;
    }
    return UINT32_MAX;
}

static void test_map(void)
{
    const struct memory_range old[] = {
        {.base = 0, .size = 16 * MIB, .kind = MEMORY_RESERVED},
        {.base = 16 * MIB, .size = 8 * MIB, .kind = MEMORY_KERNEL},
        {.base = 24 * MIB, .size = 40 * MIB, .kind = MEMORY_FREE},
        {.base = 64 * MIB, .size = 4 * MIB, .kind = MEMORY_BOOTFS},
        {.base = 68 * MIB, .size = 60 * MIB, .kind = MEMORY_FREE},
        {.base = 128 * MIB, .size = MIB, .kind = MEMORY_ACPI_RECLAIM},
    };
    struct memory_range r[32];
    struct memmap m = {.range = r, .capacity = 32};
    const struct boot_span images[] = {{32 * MIB, 5000}, {100 * MIB, 2 * MIB}, {0, 0}};
    const struct boot_kept kept[] = {{.unit = 0x9050000,
                                      .span = {{40 * MIB + 4096, 4096},
                                               {40 * MIB + 8192, 4096},
                                               {},
                                               {48 * MIB, 2 * MIB}}}};
    warm_map(&m, old, 6, 16 * MIB, images, 3, kept, 1);
    CHECK(!m.overflow);
    CHECK(kind_at(&m, 0) == MEMORY_RESERVED);
    CHECK(kind_at(&m, 16 * MIB) == MEMORY_KERNEL);
    CHECK(kind_at(&m, 24 * MIB) == MEMORY_FREE);
    CHECK(kind_at(&m, 32 * MIB + 4096) == MEMORY_BOOTFS); // whole pages
    CHECK(kind_at(&m, 32 * MIB + 8192) == MEMORY_FREE);
    CHECK(kind_at(&m, 40 * MIB + 4096) == MEMORY_KEPT);
    CHECK(kind_at(&m, 40 * MIB + 8192) == MEMORY_KEPT);
    CHECK(kind_at(&m, 40 * MIB + 12288) == MEMORY_FREE);
    CHECK(kind_at(&m, 49 * MIB) == MEMORY_KEPT);
    CHECK(kept_sound(r, m.count, &kept[0]));
    CHECK(kind_at(&m, 64 * MIB) == MEMORY_FREE); // the old images are given back
    CHECK(kind_at(&m, 101 * MIB) == MEMORY_BOOTFS);
    CHECK(kind_at(&m, 128 * MIB) == MEMORY_ACPI_RECLAIM);
    for (uint32_t i = 1; i < m.count; i++)
        CHECK(r[i - 1].base + r[i - 1].size <= r[i].base);

    // A second warm boot keeps what the first kept, with or without a record:
    // a unit nobody adopts may still be reading it.
    struct memory_range r2[32];
    struct memmap again = {.range = r2, .capacity = 32};
    warm_map(&again, r, m.count, 16 * MIB, images, 0, kept, 0);
    CHECK(kind_at(&again, 40 * MIB + 4096) == MEMORY_KEPT);
    CHECK(kind_at(&again, 49 * MIB) == MEMORY_KEPT);
    CHECK(kept_sound(r2, again.count, &kept[0]));
    CHECK(kind_at(&again, 101 * MIB) == MEMORY_FREE);

    struct memmap small = {.range = r2, .capacity = 3};
    warm_map(&small, old, 6, 16 * MIB, images, 0, kept, 0);
    CHECK(small.overflow);
}

static void test_kept(void)
{
    const struct memory_range map[] = {
        {.base = 16 * MIB, .size = MIB, .kind = MEMORY_RESERVED},
        {.base = 32 * MIB, .size = MIB, .kind = MEMORY_KEPT},
        {.base = 33 * MIB, .size = MIB, .kind = MEMORY_KEPT}, // adjacent
        {.base = 34 * MIB, .size = 8 * MIB, .kind = MEMORY_FREE},
    };
    struct boot_kept k = {
        .span = {{32 * MIB, 4096}, {32 * MIB + 8192, 4096}, {}, {32 * MIB + 65536, MIB}}};
    CHECK(kept_sound(map, 4, &k)); // across two ranges
    k.span[KEPT_BANKS].size = 2 * MIB;
    CHECK(!kept_sound(map, 4, &k)); // into free memory
    k.span[KEPT_BANKS] = (struct boot_span){32 * MIB + 8192, 4096};
    CHECK(!kept_sound(map, 4, &k)); // over the table
    k.span[KEPT_BANKS] = (struct boot_span){32 * MIB + 65536 + 8, 4096};
    CHECK(!kept_sound(map, 4, &k)); // not a page
    k.span[KEPT_BANKS] = (struct boot_span){16 * MIB, 4096};
    CHECK(!kept_sound(map, 4, &k));
    k.span[KEPT_BANKS] = (struct boot_span){};
    CHECK(!kept_sound(map, 4, &k));

    uint64_t base = 16 * MIB + 100, length = 100, limit = UINT64_C(1) << 39;
    CHECK(reserved_sound(map, 4, limit, &base, &length));
    CHECK(base == 16 * MIB && length == 4096);
    base = MIB, length = 0;
    CHECK(!reserved_sound(map, 4, limit, &base, &length));
    base = UINT64_MAX - 100, length = 200;
    CHECK(!reserved_sound(map, 4, limit, &base, &length));
    base = limit - 4096, length = 8192;
    CHECK(!reserved_sound(map, 4, limit, &base, &length));
    base = 34 * MIB - 4096, length = 8192; // kept, then free
    CHECK(!reserved_sound(map, 4, limit, &base, &length));
    base = 40 * MIB, length = 4096;
    CHECK(!reserved_sound(map, 4, limit, &base, &length));
}

int main(void)
{
    test_kept();
    test_note();
    test_map();
    return TEST_RESULT();
}
