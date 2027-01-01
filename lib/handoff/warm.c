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
              const struct boot_span *images, size_t n_images, const struct boot_span *kept,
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
    for (size_t i = 0; i < n_kept; i++)
        set_span(out, kept[i], MEMORY_RESERVED);
}
