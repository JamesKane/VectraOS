// SPDX-License-Identifier: BSD-2-Clause
// Pure rules of a warm boot (platform §4.4): whether a kernel takes this
// build's BootInfo, and the memory map the running kernel gives the next one.
#pragma once
#include <handoff/memmap.h>
#include <stddef.h>

// The note a kernel carries, loaded with its read-only data: "VectraOS", type 3,
// the stamp of the BootInfo it was built for.
struct bootinfo_note {
    uint32_t name_size, desc_size, type;
    char name[12];
    uint64_t stamp;
};

#define BOOTINFO_NOTE(s)                                                                           \
    {.name_size = 9, .desc_size = 8, .type = 3, .name = "VectraOS", .stamp = (s)}

// Whether the loaded image holds the note for `stamp`.
bool bootinfo_noted(const void *image, size_t size, uint64_t stamp);

// The next boot's map from this one's `n` ranges: what held the old kernel and
// its images is free, the kernel region is the kernel's again, the `images` (in
// whole pages) are BOOTFS and every span of the `kept` records is KEPT.
// Everything else, earlier kept spans included, stays. Check out->overflow.
void warm_map(struct memmap *out, const struct memory_range *old, uint32_t n, uint64_t region,
              const struct boot_span *images, size_t n_images, const struct boot_kept *kept,
              size_t n_kept);

// Whether every span of k may be read and written as a unit's tables: whole
// pages that the map lists as KEPT (so no kernel has allocated them), no two
// overlapping.
bool kept_sound(const struct memory_range *ranges, uint32_t n, const struct boot_kept *k);

// Whether [base, base + length), widened to whole pages, may be a device's
// reserved range: not empty, not wrapping, below `limit`, and clear of all
// memory a kernel allocates, reclaims or keeps. *base and *length are widened.
bool reserved_sound(const struct memory_range *ranges, uint32_t n, uint64_t limit, uint64_t *base,
                    uint64_t *length);
