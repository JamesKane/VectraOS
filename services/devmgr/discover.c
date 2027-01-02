// SPDX-License-Identifier: BSD-2-Clause
// Boot (drivers §4.1): the firmware's static tables, then PCI over MCFG, never
// reading a bus no allocation decodes. Both are read through windows of the
// lease on all hardware.
#include "devmgr.h"
#include <acpidev/acpidev.h>
#include <ns/ns.h>
#include <rt/string.h>

#define PAGE ((uint64_t)VX_PAGE_SIZE)
#define TABLE_MAPS 64

bool map_range(struct handle lease, uint64_t base, uint64_t length, uint32_t type, uint32_t access,
               struct mapping *out)
{
    *out = (struct mapping){.base = base, .length = length};
    enum vx_status status = vx_window_create(lease, base, length, type, &out->window);
    if (status == VX_OK) {
        status = vx_map(vx_self(), out->window, 0, length, 0, access, &out->at);
        if (status == VX_OK)
            return true;
        vx_close(&out->window);
    }
    vx_print("devmgr: no window at %llx for %llu bytes: %d", (unsigned long long)base,
             (unsigned long long)length, status);
    return false;
}

void unmap_range(struct mapping *m)
{
    if (m->window.value) {
        (void)vx_unmap(vx_self(), m->at, m->length);
        vx_close(&m->window);
    }
    *m = (struct mapping){};
}

// ---- the firmware's tables ----

struct tables {
    struct handle lease;
    struct mapping map[TABLE_MAPS];
    unsigned count;
};

static const void *table_map(void *context, uint64_t phys, size_t len)
{
    struct tables *t = context;
    if (!len || phys > UINT64_MAX - len - PAGE)
        return nullptr;
    for (unsigned i = 0; i < t->count; i++) {
        const struct mapping *m = &t->map[i];
        if (phys >= m->base && phys + len <= m->base + m->length)
            return (const void *)(uintptr_t)(m->at + (phys - m->base));
    }
    uint64_t base = phys & ~(PAGE - 1), end = (phys + len + PAGE - 1) & ~(PAGE - 1);
    if (t->count == TABLE_MAPS ||
        !map_range(t->lease, base, end - base, 3, VX_MAP_READ, &t->map[t->count]))
        return nullptr;
    const struct mapping *m = &t->map[t->count++];
    return (const void *)(uintptr_t)(m->at + (phys - m->base));
}

// ---- config space ----

static volatile uint8_t *config_at(struct segment *s, uint32_t bdf, uint32_t offset)
{
    uint32_t bus = bdf >> 8;
    // Another allocation of the same segment may be the one that decodes it.
    for (unsigned i = 0; (bus < s->first || bus > s->last) && i < s->machine->segments; i++) {
        struct segment *other = &s->machine->segment[i];
        if (other->number == s->number && bus >= other->first && bus <= other->last)
            s = other;
    }
    if (bus < s->first || bus > s->last || offset >= 4096)
        return nullptr;
    uint64_t base = s->base + bus * BUS_BYTES;
    if (!s->bus.window.value || s->bus.base != base) {
        unmap_range(&s->bus);
        if (base == s->refused ||
            !map_range(s->lease, base, BUS_BYTES, 1, VX_MAP_READ | VX_MAP_WRITE, &s->bus)) {
            s->bus = (struct mapping){};
            s->refused = base;
            return nullptr;
        }
    }
    return (volatile uint8_t *)(uintptr_t)(s->bus.at + ((uint64_t)(bdf & 0xff) << 12) + offset);
}

static uint32_t config_read(void *ctx, uint32_t bdf, uint32_t offset, unsigned width)
{
    volatile uint8_t *p = config_at(ctx, bdf, offset);
    if (!p)
        return UINT32_MAX >> (32 - 8 * width);
    if (width == 1)
        return *p;
    if (width == 2)
        return *(volatile uint16_t *)p;
    return *(volatile uint32_t *)p;
}

static void config_write(void *ctx, uint32_t bdf, uint32_t offset, unsigned width, uint32_t v)
{
    volatile uint8_t *p = config_at(ctx, bdf, offset);
    if (!p)
        return;
    if (width == 1)
        *p = (uint8_t)v;
    else if (width == 2)
        *(volatile uint16_t *)p = (uint16_t)v;
    else
        *(volatile uint32_t *)p = v;
}

// Time is slept only when a function is stopped.
static void sleep_us(void *ctx, uint32_t us)
{
    (void)ctx;
    struct handle never = {};
    uint64_t bits;
    if (vx_signal_create(&never) == VX_OK)
        (void)vx_signal_wait(never, 1, devmgr_now() + us * UINT64_C(1000), 0, &bits);
    vx_close(&never);
}

struct segment *segment_of(struct machine *m, uint16_t number)
{
    for (unsigned i = 0; i < m->segments; i++)
        if (m->segment[i].number == number)
            return &m->segment[i];
    return nullptr;
}

static void enumerate(struct machine *m, struct segment *s)
{
    size_t first = m->functions, left = 0;
    m->functions += pci_enumerate(&s->ops, s->number, s->first, s->last, &m->function[first],
                                  DEVICES_MAX - first, &left);
    m->left_out += left;
    for (size_t i = first; i < m->functions; i++) {
        struct pci_function *f = &m->function[i];
        if (f->parent != PCI_NONE)
            f->parent += (uint32_t)first;
        // A bridge forwards for what is behind it; a display keeps what firmware
        // may have it scanning out.
        if (pci_sweepable(f))
            pci_master_off(&s->ops, f);
    }
}

// Before the first stream of the segment (drivers §3.4), once. The kernel takes
// it only for a segment a unit serves.
static void exclude(struct machine *m, uint16_t segment)
{
    // With functions unrecorded their ranges are unknown; the grant plan refuses
    // them all (devrec_grant), so no stream is made.
    struct vx_range ranges[32];
    size_t hosts = 0;
    const char *why =
        devrec_host_windows(m->acpi, m->alloc, m->segments, segment, m->function, m->functions,
                            &m->host[m->hosts], SEGMENTS_MAX - m->hosts, &hosts);
    enum vx_status status = VX_INVALID;
    if (!why) {
        size_t n = devrec_known_excluded(m->acpi, m->alloc, m->segments, segment, m->function,
                                         m->functions, ranges, 32);
        status = vx_stream_exclude(m->lease, segment, ranges, (uint32_t)n);
        if (status == VX_OK || status == VX_BUSY)
            m->hosts += hosts;
        else
            why = "the kernel refused the ranges";
    }
    if (why) {
        vx_print("devmgr: segment %u: host windows unknown: %s", segment, why);
        m->windows_known = false;
        size_t n = devrec_excluded(m->function, m->functions, segment, ranges, 32);
        status = vx_stream_exclude(m->lease, segment, ranges, (uint32_t)n);
    }
    if (status != VX_OK)
        vx_print("devmgr: segment %u has no DMA ranges set aside: %d", segment, status);
}

bool discover(struct machine *m, uint64_t rsdp)
{
    static struct tables tables;
    static struct acpi_platform platform;
    tables.lease = m->lease;
    const struct acpi_memory memory = {table_map, &tables};
#if defined(__aarch64__)
    enum acpi_error error = acpi_parse(&memory, rsdp, ACPI_ARM64, &platform);
#else
    enum acpi_error error = acpi_parse(&memory, rsdp, ACPI_AMD64, &platform);
#endif
    if (error == ACPI_OK)
        m->acpi = acpi_ask(&platform, &memory);
    for (unsigned i = 0; i < tables.count; i++)
        unmap_range(&tables.map[i]);
    tables.count = 0;
    if (error != ACPI_OK) {
        vx_print("devmgr: no firmware tables at %llx: %d", (unsigned long long)rsdp, error);
        return false;
    }
    memcpy(m->oem, platform.oem, sizeof m->oem);
    memcpy(m->oem_table, platform.oem_table, sizeof m->oem_table);
    for (uint32_t i = 0; i < platform.ecams && m->segments < SEGMENTS_MAX; i++) {
        const struct acpi_ecam *e = &platform.ecam[i];
        if (e->first_bus > e->last_bus || e->base % BUS_BYTES)
            continue;
        m->alloc[m->segments] =
            (struct devrec_alloc){.segment = e->segment,
                                  .first = e->first_bus,
                                  .last = e->last_bus,
                                  .ecam = {e->base + e->first_bus * BUS_BYTES,
                                           (uint64_t)(e->last_bus - e->first_bus + 1) * BUS_BYTES}};
        struct segment *s = &m->segment[m->segments++];
        *s = (struct segment){.base = e->base,
                              .number = e->segment,
                              .first = e->first_bus,
                              .last = e->last_bus,
                              .lease = m->lease,
                              .machine = m};
        s->ops = (struct pci_ops){config_read, config_write, sleep_us, s};
    }
    for (unsigned i = 0; i < m->segments; i++)
        enumerate(m, &m->segment[i]);
    // Every allocation of a segment is read before its ranges are said.
    m->windows_known = m->segments != 0;
    for (unsigned i = 0; i < m->segments; i++)
        if (segment_of(m, m->segment[i].number) == &m->segment[i])
            exclude(m, m->segment[i].number);
    return true;
}
