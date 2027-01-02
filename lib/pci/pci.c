// SPDX-License-Identifier: BSD-2-Clause
#include <pci/pci.h>
#include <rt/string.h>

enum : uint32_t {
    CFG_VENDOR = 0x00,
    CFG_DEVICE = 0x02,
    CFG_COMMAND = 0x04,
    CFG_STATUS = 0x06,
    CFG_REVISION = 0x08,
    CFG_PROGIF = 0x09,
    CFG_SUBCLASS = 0x0a,
    CFG_CLASS = 0x0b,
    CFG_HEADER = 0x0e,
    CFG_BAR0 = 0x10,
    CFG_SECONDARY = 0x19,
    CFG_SUBORDINATE = 0x1a,
    CFG_MEMORY_BASE = 0x20,
    CFG_MEMORY_LIMIT = 0x22,
    CFG_PREFETCH_BASE = 0x24,
    CFG_PREFETCH_LIMIT = 0x26,
    CFG_PREFETCH_BASE_HIGH = 0x28,
    CFG_PREFETCH_LIMIT_HIGH = 0x2c,
    CFG_SUBVENDOR = 0x2c,
    CFG_SUBSYSTEM = 0x2e,
    CFG_CAPABILITIES = 0x34,
    // In the PCI Express capability.
    EXP_DEVICE_CAPS = 0x04,
    EXP_DEVICE_CONTROL = 0x08,
    EXP_RELAXED_ORDERING = 0x10, // of Device Control
    EXP_DEVICE_STATUS = 0x0a,
};

#define COMMAND_IO 0x1u
#define COMMAND_MEMORY 0x2u
#define COMMAND_MASTER 0x4u
#define COMMAND_INTX_OFF 0x400u
#define STATUS_CAPABILITIES 0x10u
#define CAP_MSI 0x05
#define CAP_EXPRESS 0x10
#define CAP_MSIX 0x11
#define CAPS_MAX 48
#define EXP_FLR_CAPABLE (1u << 28)
#define EXP_FLR (1u << 15)
#define EXP_TRANSACTIONS_PENDING (1u << 5)

static uint32_t rd(const struct pci_ops *ops, uint32_t bdf, uint32_t at, unsigned width)
{
    return ops->read(ops->ctx, bdf, at, width);
}

static void wr(const struct pci_ops *ops, uint32_t bdf, uint32_t at, unsigned width, uint32_t v)
{
    ops->write(ops->ctx, bdf, at, width, v);
}

// Sized with decoding off, so that the all-ones address claims nothing.
static void read_bars(const struct pci_ops *ops, struct pci_function *f, unsigned count)
{
    uint32_t bdf = pci_bdf(f);
    uint32_t command = rd(ops, bdf, CFG_COMMAND, 2);
    wr(ops, bdf, CFG_COMMAND, 2, command & ~(COMMAND_IO | COMMAND_MEMORY));
    for (unsigned i = 0; i < count; i++) {
        uint32_t at = CFG_BAR0 + 4 * i;
        uint32_t low = rd(ops, bdf, at, 4);
        wr(ops, bdf, at, 4, UINT32_MAX);
        uint32_t mask_low = rd(ops, bdf, at, 4);
        wr(ops, bdf, at, 4, low);
        struct pci_bar *b = &f->bar[i];
        if (low & 1) {
            uint32_t mask = mask_low & ~3u;
            b->flags = PCI_BAR_IO;
            b->base = low & ~3u;
            b->size = mask ? (~mask & 0xffff) + 1 : 0;
            continue;
        }
        bool wide = (low >> 1 & 3) == 2 && i + 1 < count;
        uint64_t address = low & ~UINT32_C(0xf), mask = mask_low & ~UINT32_C(0xf);
        if (wide) {
            uint32_t high = rd(ops, bdf, at + 4, 4);
            wr(ops, bdf, at + 4, 4, UINT32_MAX);
            uint32_t mask_high = rd(ops, bdf, at + 4, 4);
            wr(ops, bdf, at + 4, 4, high);
            address |= (uint64_t)high << 32;
            mask |= (uint64_t)mask_high << 32;
        } else if (mask) {
            mask |= UINT64_C(0xffffffff00000000);
        }
        b->flags = (wide ? PCI_BAR_64 : 0) | (low & 8 ? PCI_BAR_PREFETCH : 0);
        b->base = address;
        b->size = mask ? ~mask + 1 : 0;
        // A size that is no power of two, or a base not aligned to it, is a
        // device not to be believed.
        if (b->size & (b->size - 1) || (b->size && address & (b->size - 1))) {
            b->size = 0;
            b->flags |= PCI_BAR_BAD;
        }
        i += wide;
    }
    wr(ops, bdf, CFG_COMMAND, 2, command);
}

static void read_windows(const struct pci_ops *ops, struct pci_function *f)
{
    uint32_t bdf = pci_bdf(f);
    uint32_t base = rd(ops, bdf, CFG_MEMORY_BASE, 2) & 0xfff0;
    uint32_t limit = rd(ops, bdf, CFG_MEMORY_LIMIT, 2) & 0xfff0;
    if (base <= limit) {
        f->window_base[0] = (uint64_t)base << 16;
        f->window_end[0] = ((uint64_t)limit << 16) + 0x100000;
    }
    uint32_t pbase = rd(ops, bdf, CFG_PREFETCH_BASE, 2);
    uint32_t plimit = rd(ops, bdf, CFG_PREFETCH_LIMIT, 2);
    uint64_t from = (uint64_t)(pbase & 0xfff0) << 16, to = (uint64_t)(plimit & 0xfff0) << 16;
    if ((pbase & 0xf) == 1) {
        from |= (uint64_t)rd(ops, bdf, CFG_PREFETCH_BASE_HIGH, 4) << 32;
        to |= (uint64_t)rd(ops, bdf, CFG_PREFETCH_LIMIT_HIGH, 4) << 32;
    }
    if (from <= to && to <= UINT64_MAX - 0x100000) {
        f->window_base[1] = from;
        f->window_end[1] = to + 0x100000;
    }
}

static void read_capabilities(const struct pci_ops *ops, struct pci_function *f)
{
    uint32_t bdf = pci_bdf(f);
    if (!(rd(ops, bdf, CFG_STATUS, 2) & STATUS_CAPABILITIES))
        return;
    uint32_t at = rd(ops, bdf, CFG_CAPABILITIES, 1) & 0xfc;
    for (unsigned i = 0; i < CAPS_MAX && at >= 0x40; i++) {
        uint32_t id = rd(ops, bdf, at, 1);
        if (id == CAP_MSI && at + 4 <= 256) {
            f->msi = (uint16_t)at;
        } else if (id == CAP_EXPRESS && at + 0x14 <= 256) {
            f->express = (uint16_t)at;
            f->flr = rd(ops, bdf, at + EXP_DEVICE_CAPS, 4) & EXP_FLR_CAPABLE;
        } else if (id == CAP_MSIX && at + 12 <= 256) {
            f->msix = (uint16_t)at;
            f->msix_count = (uint16_t)((rd(ops, bdf, at + 2, 2) & 0x7ff) + 1);
            uint32_t table = rd(ops, bdf, at + 4, 4), pba = rd(ops, bdf, at + 8, 4);
            f->msix_table_bar = table & 7;
            f->msix_table = table & ~7u;
            f->msix_pba_bar = pba & 7;
            f->msix_pba = pba & ~7u;
        }
        at = rd(ops, bdf, at + 1, 1) & 0xfc;
    }
    // A table outside its BAR is no table.
    const struct pci_bar *b = f->msix_table_bar < PCI_BARS ? &f->bar[f->msix_table_bar] : nullptr;
    if (f->msix && (!b || (uint64_t)f->msix_table + 16u * f->msix_count > b->size)) {
        f->msix = 0;
        f->msix_count = 0;
    }
}

struct walk {
    const struct pci_ops *ops;
    uint16_t segment;
    uint8_t first, last;
    struct pci_function *out;
    size_t max, count, left_out;
    uint32_t seen[8]; // buses walked: no bridge leads back
};

static void scan_bus(struct walk *w, uint8_t bus, uint32_t parent, unsigned depth);

// False if nothing answers.
static bool scan_function(struct walk *w, uint8_t bus, uint8_t device, uint8_t function,
                          uint32_t parent, unsigned depth, bool *multi)
{
    struct pci_function f = {.segment = w->segment,
                             .bus = bus,
                             .device = device,
                             .function = function,
                             .parent = parent};
    uint32_t bdf = pci_bdf(&f);
    f.vendor = (uint16_t)rd(w->ops, bdf, CFG_VENDOR, 2);
    if (f.vendor == 0xffff || !f.vendor)
        return false;
    f.id = (uint16_t)rd(w->ops, bdf, CFG_DEVICE, 2);
    f.revision = (uint8_t)rd(w->ops, bdf, CFG_REVISION, 1);
    f.progif = (uint8_t)rd(w->ops, bdf, CFG_PROGIF, 1);
    f.subclass = (uint8_t)rd(w->ops, bdf, CFG_SUBCLASS, 1);
    f.class_code = (uint8_t)rd(w->ops, bdf, CFG_CLASS, 1);
    uint32_t header = rd(w->ops, bdf, CFG_HEADER, 1);
    if (multi)
        *multi = header & 0x80;
    header &= 0x7f;
    f.bridge = header == 1;
    if (header == 0) {
        f.subvendor = (uint16_t)rd(w->ops, bdf, CFG_SUBVENDOR, 2);
        f.subsystem = (uint16_t)rd(w->ops, bdf, CFG_SUBSYSTEM, 2);
        read_bars(w->ops, &f, PCI_BARS);
    } else if (header == 1) {
        f.secondary = (uint8_t)rd(w->ops, bdf, CFG_SECONDARY, 1);
        f.subordinate = (uint8_t)rd(w->ops, bdf, CFG_SUBORDINATE, 1);
        read_bars(w->ops, &f, 2);
        read_windows(w->ops, &f);
    }
    if (header <= 1)
        read_capabilities(w->ops, &f);
    uint32_t index = PCI_NONE;
    if (w->count < w->max) {
        index = (uint32_t)w->count;
        w->out[w->count++] = f;
    } else {
        w->left_out++;
    }
    if (f.bridge && f.secondary > bus)
        scan_bus(w, f.secondary, index, depth + 1);
    return true;
}

static void scan_bus(struct walk *w, uint8_t bus, uint32_t parent, unsigned depth)
{
    if (depth > 16 || bus < w->first || bus > w->last || w->seen[bus / 32] & 1u << bus % 32)
        return;
    w->seen[bus / 32] |= 1u << bus % 32;
    for (unsigned device = 0; device < 32; device++) {
        bool multi = false;
        if (!scan_function(w, bus, (uint8_t)device, 0, parent, depth, &multi) || !multi)
            continue;
        for (unsigned function = 1; function < 8; function++)
            (void)scan_function(w, bus, (uint8_t)device, (uint8_t)function, parent, depth, nullptr);
    }
}

size_t pci_enumerate(const struct pci_ops *ops, uint16_t segment, uint8_t first, uint8_t last,
                     struct pci_function *out, size_t max, size_t *left_out)
{
    struct walk w = {
        .ops = ops, .segment = segment, .first = first, .last = last, .out = out, .max = max};
    scan_bus(&w, first, PCI_NONE, 0);
    if (left_out)
        *left_out = w.left_out;
    return w.count;
}

void pci_master_off(const struct pci_ops *ops, const struct pci_function *f)
{
    uint32_t bdf = pci_bdf(f);
    wr(ops, bdf, CFG_COMMAND, 2, rd(ops, bdf, CFG_COMMAND, 2) & ~COMMAND_MASTER);
}

void pci_decode(const struct pci_ops *ops, const struct pci_function *f)
{
    uint32_t bdf = pci_bdf(f);
    wr(ops, bdf, CFG_COMMAND, 2, rd(ops, bdf, CFG_COMMAND, 2) | COMMAND_MEMORY);
}

void pci_enable(const struct pci_ops *ops, const struct pci_function *f)
{
    uint32_t bdf = pci_bdf(f);
    wr(ops, bdf, CFG_COMMAND, 2,
       rd(ops, bdf, CFG_COMMAND, 2) | COMMAND_MEMORY | COMMAND_MASTER | COMMAND_INTX_OFF);
}

void pci_ordered(const struct pci_ops *ops, const struct pci_function *f)
{
    if (!f->express)
        return;
    uint32_t at = f->express + EXP_DEVICE_CONTROL;
    wr(ops, pci_bdf(f), at, 2, rd(ops, pci_bdf(f), at, 2) & ~EXP_RELAXED_ORDERING);
}

bool pci_pending(const struct pci_ops *ops, const struct pci_function *f)
{
    return f->express &&
           (rd(ops, pci_bdf(f), f->express + EXP_DEVICE_STATUS, 2) & EXP_TRANSACTIONS_PENDING);
}

size_t pci_sweep(const struct pci_ops *ops, uint16_t segment, const struct pci_function *f,
                 size_t n, size_t *swept)
{
    for (size_t i = 0; i < n; i++) {
        if (f[i].segment == segment && pci_sweepable(&f[i])) {
            pci_master_off(ops, &f[i]);
            ++*swept;
        }
    }
    for (unsigned ms = 0;; ms++) {
        size_t pending = 0;
        for (size_t i = 0; i < n; i++)
            pending += f[i].segment == segment && pci_sweepable(&f[i]) && pci_pending(ops, &f[i]);
        if (!pending || ms == 500)
            return pending;
        ops->sleep_us(ops->ctx, 1000);
    }
}

// True once it has no request outstanding.
static bool drained(const struct pci_ops *ops, const struct pci_function *f)
{
    if (!f->express)
        return true;
    for (unsigned ms = 0;; ms++) {
        if (!(rd(ops, pci_bdf(f), f->express + EXP_DEVICE_STATUS, 2) & EXP_TRANSACTIONS_PENDING))
            return true;
        if (ms == 250)
            return false;
        ops->sleep_us(ops->ctx, 1000);
    }
}

enum pci_stopped pci_function_stop(const struct pci_ops *ops, const struct pci_function *f)
{
    uint32_t bdf = pci_bdf(f);
    uint32_t command = rd(ops, bdf, CFG_COMMAND, 2);
    command = (command & ~COMMAND_MASTER) | COMMAND_INTX_OFF;
    wr(ops, bdf, CFG_COMMAND, 2, command);
    if (f->msix)
        wr(ops, bdf, f->msix + 2u, 2, rd(ops, bdf, f->msix + 2u, 2) & ~0x8000u);
    if (f->msi)
        wr(ops, bdf, f->msi + 2u, 2, rd(ops, bdf, f->msi + 2u, 2) & ~1u);
    (void)rd(ops, bdf, CFG_COMMAND, 2); // what was posted has gone
    bool idle = drained(ops, f);
    if (!f->flr)
        return idle ? PCI_STOPPED_QUIET : PCI_STOPPED_UNSURE;

    uint32_t control = rd(ops, bdf, f->express + EXP_DEVICE_CONTROL, 2);
    wr(ops, bdf, f->express + EXP_DEVICE_CONTROL, 2, control | EXP_FLR);
    ops->sleep_us(ops->ctx, 100000);
    bool answered = false;
    for (unsigned ms = 0; !answered && ms <= 1000; ms += 10) {
        answered = rd(ops, bdf, CFG_VENDOR, 2) == f->vendor;
        if (!answered)
            ops->sleep_us(ops->ctx, 10000);
    }
    if (!answered)
        return PCI_STOPPED_UNSURE;
    // The header the reset cleared, as it was found, with mastering off.
    for (unsigned i = 0; i < PCI_BARS; i++) {
        const struct pci_bar *b = &f->bar[i];
        if (!b->size)
            continue;
        wr(ops, bdf, CFG_BAR0 + 4 * i, 4, (uint32_t)b->base);
        if (b->flags & PCI_BAR_64)
            wr(ops, bdf, CFG_BAR0 + 4 * i + 4, 4, (uint32_t)(b->base >> 32));
    }
    wr(ops, bdf, f->express + EXP_DEVICE_CONTROL, 2, control & ~EXP_FLR);
    wr(ops, bdf, CFG_COMMAND, 2, command);
    return PCI_STOPPED_RESET;
}
