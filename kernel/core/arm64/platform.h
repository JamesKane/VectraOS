// SPDX-License-Identifier: BSD-2-Clause
// What the arm64 kernel knows of a platform that its firmware does not say
// (M06-1 §3.4): one table, each fact keyed on a firmware table's OEM id and OEM
// table id, with where it is from.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <rt/string.h>

enum platform_fact {
    PLATFORM_TAKE_OVER, // value: the registers of an SMMUv3 firmware left on
};

static const struct platform_entry {
    char oem[7], table[9]; // an ACPI header's 6 and 8 bytes
    enum platform_fact fact;
    uint64_t value;
    const char *source;
} platform_table[] = {
    // Orange Pi 6 Plus (CIX Sky1): the PCIe SMMU is left enabled.
    {"CIXTEK", "SKY1EDK2", PLATFORM_TAKE_OVER, 0x0B010000,
     "docs/design/drivers.md §6.1; kernel.md §3.7"},
};

// Whether the platform whose IORT this is lets the unit at base be taken over.
static inline bool platform_takes_over(const void *iort, size_t length, uint64_t base)
{
    // The OEM id at 10 and the OEM table id at 16 of the header's 36 bytes.
    const uint8_t *header = iort;
    if (length < 36)
        return false;
    for (size_t i = 0; i < sizeof platform_table / sizeof *platform_table; i++) {
        const struct platform_entry *e = &platform_table[i];
        if (e->fact == PLATFORM_TAKE_OVER && e->value == base &&
            memcmp(header + 10, e->oem, 6) == 0 && memcmp(header + 16, e->table, 8) == 0)
            return true;
    }
    return false;
}
