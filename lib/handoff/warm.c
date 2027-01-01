// SPDX-License-Identifier: BSD-2-Clause
#include <handoff/warm.h>
#include <rt/string.h>

#define PAGE 4096

bool bootinfo_noted(const void *image, size_t size, uint64_t stamp)
{
    const struct bootinfo_note want = BOOTINFO_NOTE(stamp);
    static_assert(sizeof want == 32);
    const uint8_t *at = image;
    for (size_t i = 0; size >= sizeof want && i <= size - sizeof want; i += 4) {
        if (memcmp(at + i, &want, sizeof want) == 0)
            return true;
    }
    return false;
}

static void set_span(struct memmap *m, struct boot_span s, enum memory_kind kind)
{
    uint64_t base = s.address / PAGE * PAGE;
    uint64_t end = (s.address + s.size + PAGE - 1) / PAGE * PAGE;
    if (s.size)
        memmap_set(m, base, end - base, kind);
}

void warm_map(struct memmap *out, const struct memory_range *old, uint32_t n, uint64_t region,
              const struct boot_span *images, size_t n_images, const struct boot_kept *kept,
              size_t n_kept)
{
    for (uint32_t i = 0; i < n; i++) {
        enum memory_kind kind = old[i].kind;
        if (kind == MEMORY_KERNEL || kind == MEMORY_BOOTFS)
            kind = MEMORY_FREE;
        memmap_set(out, old[i].base, old[i].size, kind);
    }
    memmap_set(out, region, KERNEL_REGION_SIZE, MEMORY_KERNEL);
    for (size_t i = 0; i < n_images; i++)
        set_span(out, images[i], MEMORY_BOOTFS);
    for (size_t i = 0; i < n_kept; i++) {
        for (unsigned k = 0; k < KEPT_PARTS; k++)
            set_span(out, kept[i].span[k], MEMORY_KEPT);
    }
}

// Whether [base, end) lies inside ranges of `kind`, which may be several.
static bool covered(const struct memory_range *r, uint32_t n, uint64_t base, uint64_t end,
                    enum memory_kind kind)
{
    for (uint32_t i = 0; i < n && base < end; i++) { // the ranges are sorted
        if (r[i].kind == kind && r[i].base <= base && base < r[i].base + r[i].size)
            base = r[i].base + r[i].size;
    }
    return base >= end;
}

bool kept_sound(const struct memory_range *ranges, uint32_t n, const struct boot_kept *k)
{
    for (unsigned a = 0; a < KEPT_PARTS; a++) {
        const struct boot_span s = k->span[a];
        if (!s.size)
            continue;
        if (s.address % PAGE || s.size % PAGE || s.address + s.size < s.address ||
            !covered(ranges, n, s.address, s.address + s.size, MEMORY_KEPT))
            return false;
        for (unsigned b = 0; b < a; b++) {
            const struct boot_span t = k->span[b];
            if (t.size && s.address < t.address + t.size && t.address < s.address + s.size)
                return false;
        }
    }
    return k->span[KEPT_HEADER].size && k->span[KEPT_TABLE].size && k->span[KEPT_BANKS].size;
}

bool reserved_sound(const struct memory_range *ranges, uint32_t n, uint64_t limit, uint64_t *base,
                    uint64_t *length)
{
    uint64_t from = *base, end = from + *length;
    if (!*length || end < from || end > limit || limit % PAGE)
        return false;
    from = from / PAGE * PAGE;
    end = (end + PAGE - 1) / PAGE * PAGE;
    for (uint32_t i = 0; i < n; i++) {
        enum memory_kind kind = ranges[i].kind;
        bool memory = kind == MEMORY_FREE || kind == MEMORY_KERNEL || kind == MEMORY_BOOTFS ||
                      kind == MEMORY_ACPI_RECLAIM || kind == MEMORY_KEPT;
        if (memory && from < ranges[i].base + ranges[i].size && ranges[i].base < end)
            return false;
    }
    *base = from;
    *length = end - from;
    return true;
}
