// SPDX-License-Identifier: BSD-2-Clause
#include <handoff/memmap.h>
#include <rt/string.h>

#define GIB (UINT64_C(1) << 30)
#define MIB (UINT64_C(1) << 20)

static uint64_t end_of(const struct memory_range *r)
{
    return r->base + r->size;
}

static void insert(struct memmap *m, uint32_t at, struct memory_range r)
{
    if (m->count == m->capacity) {
        m->overflow = true;
        return;
    }
    memmove(&m->range[at + 1], &m->range[at], (m->count - at) * sizeof r);
    m->range[at] = r;
    m->count++;
}

static void erase(struct memmap *m, uint32_t at)
{
    m->count--;
    memmove(&m->range[at], &m->range[at + 1], (m->count - at) * sizeof m->range[0]);
}

void memmap_set(struct memmap *m, uint64_t base, uint64_t size, enum memory_kind kind)
{
    if (!size || base + size < base)
        return;
    uint64_t end = base + size;

    // Cut away what the new range covers.
    for (uint32_t i = 0; i < m->count;) {
        struct memory_range r = m->range[i];
        if (end_of(&r) <= base || r.base >= end) {
            i++;
            continue;
        }
        erase(m, i);
        if (r.base < base) {
            insert(m, i,
                   (struct memory_range){.base = r.base, .size = base - r.base, .kind = r.kind});
            i++;
        }
        if (end_of(&r) > end) {
            insert(m, i,
                   (struct memory_range){.base = end, .size = end_of(&r) - end, .kind = r.kind});
            i++;
        }
    }
    uint32_t at = 0;
    while (at < m->count && m->range[at].base < base)
        at++;
    insert(m, at, (struct memory_range){.base = base, .size = size, .kind = kind});
    if (m->overflow)
        return;

    // Merge with equal neighbours.
    if (at + 1 < m->count && m->range[at + 1].kind == kind && m->range[at + 1].base == end) {
        m->range[at].size += m->range[at + 1].size;
        erase(m, at + 1);
    }
    if (at && m->range[at - 1].kind == kind && end_of(&m->range[at - 1]) == base) {
        m->range[at - 1].size += m->range[at].size;
        erase(m, at);
    }
}

void memmap_reserve_memory(struct memmap *m, uint64_t base, uint64_t size)
{
    if (!size || base + size < base || base + size > UINT64_MAX - 0xfff)
        return;
    uint64_t end = (base + size + 0xfff) & ~UINT64_C(0xfff);
    base &= ~UINT64_C(0xfff);
    // Each turn reserves one range's part, and the map is looked at anew.
    for (uint32_t i = 0; i < m->count && !m->overflow;) {
        const struct memory_range *r = &m->range[i];
        if (end_of(r) <= base || r->base >= end || r->kind == MEMORY_RESERVED ||
            r->kind == MEMORY_MMIO) {
            i++;
            continue;
        }
        uint64_t from = r->base > base ? r->base : base;
        uint64_t to = end_of(r) < end ? end_of(r) : end;
        memmap_set(m, from, to - from, MEMORY_RESERVED);
        i = 0;
    }
}

// The lowest (or highest) place for size in [from, to) inside one free range,
// 2 MiB aligned and not crossing a GiB.
static uint64_t fit(const struct memory_range *r, uint64_t size, uint64_t from, uint64_t to,
                    bool highest)
{
    uint64_t low = r->base > from ? r->base : from;
    uint64_t high = end_of(r) < to ? end_of(r) : to;
    low = (low + 2 * MIB - 1) & ~(2 * MIB - 1);
    if (high < low || high - low < size)
        return 0;
    if (highest) {
        uint64_t at = (high - size) & ~(2 * MIB - 1);
        if (at / GIB != (at + size - 1) / GIB)
            at = ((at + size - 1) / GIB * GIB - size) & ~(2 * MIB - 1);
        return at >= low ? at : 0;
    }
    if (low / GIB != (low + size - 1) / GIB)
        low = (low / GIB + 1) * GIB;
    return low + size <= high ? low : 0;
}

uint64_t memmap_place(const struct memmap *m, enum placement_arch arch, uint64_t size)
{
    for (uint32_t i = 0; i < m->count; i++) {
        if (m->range[i].kind != MEMORY_FREE)
            continue;
        uint64_t at = fit(&m->range[i], size, 4 * GIB, 128 * GIB, false);
        if (at)
            return at;
    }
    uint64_t from = arch == PLACE_ARM64 ? GIB : 16 * MIB;
    uint64_t to = arch == PLACE_ARM64 ? 4 * GIB : 2 * GIB;
    for (uint32_t i = m->count; i > 0; i--) {
        if (m->range[i - 1].kind != MEMORY_FREE)
            continue;
        uint64_t at = fit(&m->range[i - 1], size, from, to, true);
        if (at)
            return at;
    }
    return 0;
}

void memmap_leave_out(struct memmap *m, uint64_t limit)
{
    // Each turn marks one range's part, and the map is looked at anew.
    for (uint32_t i = 0; i < m->count && !m->overflow;) {
        const struct memory_range r = m->range[i];
        if (end_of(&r) <= limit ||
            (r.kind != MEMORY_FREE && r.kind != MEMORY_ACPI_RECLAIM && r.kind != MEMORY_ACPI_NVS)) {
            i++;
            continue;
        }
        uint64_t from = r.base > limit ? r.base : limit;
        memmap_set(m, from, end_of(&r) - from, MEMORY_UNUSABLE);
        i = 0;
    }
}
