// SPDX-License-Identifier: BSD-2-Clause
#include <devrec/devrec.h>
#include <rt/string.h>

#define CONFIG_SIZE 4096u
#define LOW_END UINT64_C(0x100000000)
#define ADDRESS_END (UINT64_C(1) << 52)

struct span {
    uint64_t base, end;
};

// The pages [base, base + size) touches; empty if it is no range of addresses.
static struct span pages(uint64_t base, uint64_t size, uint64_t page)
{
    if (!size || !base || base >= ADDRESS_END || size > ADDRESS_END - base)
        return (struct span){};
    return (struct span){base & ~(page - 1), (base + size + page - 1) & ~(page - 1)};
}

static bool meet(struct span a, struct span b)
{
    return a.base < b.end && b.base < a.end;
}

// The pages a memory BAR may decode: one for a size not to be believed.
static struct span occupied(const struct pci_bar *b, uint64_t page)
{
    if (b->flags & PCI_BAR_IO)
        return (struct span){};
    return pages(b->base, b->flags & PCI_BAR_BAD ? 1 : b->size, page);
}

// Whether every bridge above f forwards all of s: else the device only claims
// those addresses, and they are someone else's. A function of the root bus is
// taken at its word until the host bridge's windows are read (M6).
static bool forwarded(const struct devrec_bus *bus, const struct pci_function *f, struct span s)
{
    for (unsigned depth = 0; f->parent != PCI_NONE && depth < 32; depth++) {
        if (f->parent >= bus->functions)
            return false;
        f = &bus->function[f->parent];
        bool inside = false;
        for (unsigned w = 0; w < 2; w++)
            inside |= s.base >= f->window_base[w] && s.end <= f->window_end[w];
        if (!inside)
            return false;
    }
    return f->parent == PCI_NONE;
}

// Whether memory BAR b of function which may be given to it.
static bool usable(const struct devrec_bus *bus, size_t which, unsigned b);

// Whether anything that is not function which's has a byte in s.
static bool shared(const struct devrec_bus *bus, size_t which, struct span s)
{
    for (size_t i = 0; i < bus->functions; i++) {
        if (i == which)
            continue;
        for (unsigned b = 0; b < PCI_BARS; b++) {
            if (meet(s, occupied(&bus->function[i].bar[b], bus->page_size)))
                return true;
        }
    }
    for (size_t i = 0; i < bus->ecams; i++) {
        struct span e = pages(bus->ecam[i].base, bus->ecam[i].length, bus->page_size);
        if (meet(s, e))
            return true;
    }
    return false;
}

static bool usable(const struct devrec_bus *bus, size_t which, unsigned b)
{
    const struct pci_function *f = &bus->function[which];
    const struct pci_bar *bar = &f->bar[b];
    if (!bar->size || bar->flags & (PCI_BAR_IO | PCI_BAR_BAD))
        return false;
    struct span s = pages(bar->base, bar->size, bus->page_size);
    return s.end != s.base && forwarded(bus, f, s) && !shared(bus, which, s);
}

static bool add(struct devrec_grant *g, const char *name, uint32_t index, struct span s,
                bool read_only)
{
    if (g->windows == DEVREC_WINDOWS_MAX)
        return false;
    struct devrec_window *w = &g->window[g->windows++];
    *w = (struct devrec_window){
        .index = index, .base = s.base, .length = s.end - s.base, .read_only = read_only};
    memcpy(w->name, name, strlen(name) + 1);
    return true;
}

// s without the table's pages, as at most three windows.
static bool add_around(struct devrec_grant *g, const char *name, struct span s, uint64_t page)
{
    uint64_t at = s.base;
    while (at < s.end) {
        uint64_t stop = s.end, resume = s.end;
        for (unsigned i = 0; i < g->tables; i++) {
            struct span t = {g->table[i].base, g->table[i].base + g->table[i].length};
            if (t.end > at && t.base < stop) {
                stop = t.base > at ? t.base : at;
                resume = t.end;
            }
        }
        if (stop > at &&
            !add(g, name, (uint32_t)((at - s.base) / page), (struct span){at, stop}, false))
            return false;
        at = resume;
    }
    return true;
}

static void keep(struct devrec_grant *g, const struct pci_function *f, uint8_t bar, uint32_t offset,
                 uint64_t size, uint64_t page)
{
    const struct pci_bar *b = &f->bar[bar];
    if (offset >= b->size || size > b->size - offset)
        return;
    struct span s = pages(b->base + offset, size, page);
    if (s.end > s.base)
        g->table[g->tables++] = (struct vx_range){s.base, s.end - s.base};
}

bool devrec_grant(const struct devrec_bus *bus, size_t which, uint64_t config, unsigned vectors,
                  struct devrec_grant *out)
{
    const struct pci_function *f = &bus->function[which];
    uint64_t page = bus->page_size;
    *out = (struct devrec_grant){.identity = {.type = 1, .requester = pci_requester(f)}};
    // Config space would share its window with a neighbour's; or functions are
    // missing from the table, and what is theirs cannot be known.
    if (page < CONFIG_SIZE || config % page || bus->left_out)
        return false;

    if (f->msix && f->msix_count && f->msix_table_bar < PCI_BARS && f->msix_pba_bar < PCI_BARS &&
        usable(bus, which, f->msix_table_bar)) {
        // The table is kept from the driver whatever its pending bits are.
        keep(out, f, f->msix_table_bar, f->msix_table, 16u * f->msix_count, page);
        if (out->tables && usable(bus, which, f->msix_pba_bar)) {
            unsigned before = out->tables;
            keep(out, f, f->msix_pba_bar, f->msix_pba, 8u * ((f->msix_count + 63u) / 64), page);
            if (out->tables > before) {
                out->table_address = f->bar[f->msix_table_bar].base + f->msix_table;
                unsigned n = vectors < f->msix_count ? vectors : f->msix_count;
                out->vectors = n < DEVREC_VECTORS_MAX ? n : DEVREC_VECTORS_MAX;
            }
        }
    }

    if (!add(out, "config", 0, (struct span){config, config + page}, true))
        return false;
    for (unsigned i = 0; i < PCI_BARS; i++) {
        const struct pci_bar *b = &f->bar[i];
        if ((!b->size && !(b->flags & PCI_BAR_BAD)) || b->flags & PCI_BAR_IO)
            continue;
        if (!usable(bus, which, i)) {
            out->refused_bars |= 1u << i;
            continue;
        }
        struct span s = pages(b->base, b->size, page);
        const char name[5] = {'b', 'a', 'r', (char)('0' + i), 0};
        if (!add_around(out, name, s, page))
            return false;
    }
    return true;
}

// Into out, sorted by base and disjoint; the closest two joined when full.
static size_t insert(struct vx_range *out, size_t n, size_t max, uint64_t base, uint64_t end)
{
    size_t at = 0;
    while (at < n && out[at].base + out[at].length < base)
        at++;
    size_t last = at;
    while (last < n && out[last].base <= end) {
        uint64_t e = out[last].base + out[last].length;
        base = out[last].base < base ? out[last].base : base;
        end = e > end ? e : end;
        last++;
    }
    if (last == at && n == max) {
        // Join the two neighbours with the least between them, then try again.
        size_t best = 1;
        uint64_t gap = UINT64_MAX;
        for (size_t i = 1; i < n; i++) {
            uint64_t between = out[i].base - (out[i - 1].base + out[i - 1].length);
            if (between < gap) {
                gap = between;
                best = i;
            }
        }
        out[best - 1].length = out[best].base + out[best].length - out[best - 1].base;
        memmove(&out[best], &out[best + 1], (n - best - 1) * sizeof *out);
        return insert(out, n - 1, max, base, end);
    }
    memmove(&out[at + 1], &out[last], (n - last) * sizeof *out);
    out[at] = (struct vx_range){base, end - base};
    return n + 1 - (last - at);
}

static size_t above(struct vx_range *out, size_t n, size_t max, uint64_t base, uint64_t end)
{
    if (end <= LOW_END || end <= base || end > ADDRESS_END)
        return n;
    return insert(out, n, max, base > LOW_END ? base : LOW_END, end);
}

size_t devrec_excluded(const struct pci_function *functions, size_t count, uint16_t segment,
                       struct vx_range *out, size_t max)
{
    if (max < 2)
        return 0;
    out[0] = (struct vx_range){0, LOW_END};
    size_t n = 1;
    for (size_t i = 0; i < count; i++) {
        const struct pci_function *f = &functions[i];
        if (f->segment != segment)
            continue;
        for (unsigned b = 0; b < PCI_BARS; b++) {
            const struct pci_bar *bar = &f->bar[b];
            struct span s = occupied(bar, 1);
            n = above(out, n, max, s.base, s.end);
        }
        for (unsigned w = 0; w < 2; w++)
            n = above(out, n, max, f->window_base[w], f->window_end[w]);
    }
    return n;
}
