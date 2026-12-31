// SPDX-License-Identifier: BSD-2-Clause
// Finding the record partition in a GPT (UEFI specification §5.3).
#include <rt/string.h>
#include <slot/slot.h>

#include "le.h"

#define HEADER_MIN 92

uint32_t slot_gpt_blocks(const struct slot_gpt *g, uint32_t block_size)
{
    return (uint32_t)(((uint64_t)g->count * g->entry_size + block_size - 1) / block_size);
}

bool slot_gpt_header(const uint8_t *b, uint32_t block_size, uint64_t at, uint64_t last_block,
                     struct slot_gpt *out)
{
    if (block_size < SLOT_SECTOR || memcmp(b, "EFI PART", 8) != 0)
        return false;
    uint32_t size = get32(b + 12);
    if (size < HEADER_MIN || size > SLOT_SECTOR || get64(b + 24) != at)
        return false;
    uint8_t header[SLOT_SECTOR];
    memcpy(header, b, size);
    memset(header + 16, 0, 4);
    if (slot_crc32(header, size) != get32(b + 16))
        return false;
    struct slot_gpt g = {
        .table = get64(b + 72),
        .count = get32(b + 80),
        .entry_size = get32(b + 84),
        .table_crc = get32(b + 88),
        .first_usable = get64(b + 40),
        .last_usable = get64(b + 48),
    };
    if (g.entry_size < 128 || g.entry_size > 4096 || g.entry_size % 8 || !g.count ||
        g.count > SLOT_GPT_TABLE_MAX / g.entry_size)
        return false;
    uint32_t blocks = slot_gpt_blocks(&g, block_size);
    if (g.table < 2 || g.table > last_block || blocks - 1 > last_block - g.table)
        return false;
    if (g.first_usable > g.last_usable || g.last_usable > last_block)
        return false;
    // No partition may be where the header or its array is.
    if ((at >= g.first_usable && at <= g.last_usable) ||
        (g.table <= g.last_usable && g.table + blocks > g.first_usable))
        return false;
    *out = g;
    return true;
}

enum slot_gpt_result slot_gpt_find(const struct slot_gpt *g, const uint8_t *table,
                                   uint32_t block_size, uint64_t esp, uint64_t copy[2])
{
    static const uint8_t type[16] = SLOT_PART_TYPE, unused[16] = {0};
    if (slot_crc32(table, (size_t)g->count * g->entry_size) != g->table_crc)
        return SLOT_GPT_DAMAGED;
    const uint8_t *record = nullptr;
    bool has_esp = false;
    for (uint32_t i = 0; i < g->count; i++) {
        const uint8_t *e = table + (size_t)i * g->entry_size;
        if (memcmp(e, unused, sizeof unused) == 0)
            continue;
        has_esp = has_esp || get64(e + 32) == esp;
        if (!record && memcmp(e, type, sizeof type) == 0)
            record = e;
    }
    if (!record || !has_esp)
        return SLOT_GPT_NONE;
    uint64_t first = get64(record + 32), last = get64(record + 40);
    if (first < g->first_usable || last > g->last_usable || last < first ||
        last - first < SLOT_PART_BYTES / block_size - 1)
        return SLOT_GPT_NONE;
    copy[0] = first;
    copy[1] = first + SLOT_PART_BYTES / 2 / block_size;
    return SLOT_GPT_FOUND;
}
