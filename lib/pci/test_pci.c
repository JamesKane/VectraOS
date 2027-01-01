// SPDX-License-Identifier: BSD-2-Clause
// Against a model configuration space: a root bus with an endpoint and a
// bridge, and an endpoint behind it.
#include <pci/pci.h>
#include <rt/string.h>
#include <rt/test.h>

#define FUNCTIONS 4

static struct model {
    uint32_t bdf;
    uint8_t cfg[256];
    uint32_t bar_mask[6];
    unsigned pending_ms; // transactions outstanding for this long
    bool silent_after_reset, reset;
} models[FUNCTIONS];
static unsigned n_models;
static uint64_t slept_us;
static bool read_outside;

static uint32_t get(const struct model *m, uint32_t at, unsigned width)
{
    uint32_t v = 0;
    for (unsigned i = 0; i < width; i++)
        v |= (uint32_t)m->cfg[at + i] << 8 * i;
    return v;
}

static void put(struct model *m, uint32_t at, unsigned width, uint32_t v)
{
    for (unsigned i = 0; i < width; i++)
        m->cfg[at + i] = (uint8_t)(v >> 8 * i);
}

static struct model *model_of(uint32_t bdf)
{
    for (unsigned i = 0; i < n_models; i++)
        if (models[i].bdf == bdf)
            return &models[i];
    return nullptr;
}

static uint32_t model_read(void *, uint32_t bdf, uint32_t at, unsigned width)
{
    if (bdf >> 8 > 1)
        read_outside = true;
    struct model *m = model_of(bdf);
    CHECK(at % width == 0 && at + width <= 256);
    if (!m || (m->reset && m->silent_after_reset))
        return UINT32_MAX >> (32 - 8 * width);
    if (at == 0x4a && m->pending_ms && slept_us / 1000 < m->pending_ms)
        return get(m, at, width) | 1u << 5;
    return get(m, at, width);
}

static void model_write(void *, uint32_t bdf, uint32_t at, unsigned width, uint32_t v)
{
    struct model *m = model_of(bdf);
    if (!m)
        return;
    if (at >= 0x10 && at < 0x28 && width == 4 && (m->cfg[0x0e] & 0x7f) == 0) {
        unsigned i = (at - 0x10) / 4;
        CHECK(!(get(m, 0x04, 2) & 3) || v != UINT32_MAX); // sized with decoding off
        put(m, at, 4, (v & m->bar_mask[i]) | (get(m, at, 4) & ~m->bar_mask[i] & 0xf));
        return;
    }
    if (at >= 0x10 && at < 0x18 && (m->cfg[0x0e] & 0x7f) == 1) {
        put(m, at, width, 0);
        return;
    }
    if (at == 0x48 && width == 2 && v & 1u << 15) { // function-level reset
        m->reset = true;
        for (unsigned i = 0; i < 6; i++)
            put(m, 0x10 + 4 * i, 4, get(m, 0x10 + 4 * i, 4) & 0xf);
        put(m, 0x04, 2, 0);
        return;
    }
    put(m, at, width, v);
}

static void model_sleep(void *, uint32_t us)
{
    slept_us += us;
}

static const struct pci_ops ops = {model_read, model_write, model_sleep, nullptr};

static struct model *add(uint32_t bdf, uint16_t vendor, uint16_t id, uint8_t header)
{
    struct model *m = &models[n_models++];
    *m = (struct model){.bdf = bdf};
    put(m, 0x00, 2, vendor);
    put(m, 0x02, 2, id);
    m->cfg[0x0e] = header;
    return m;
}

static void bar64(struct model *m, unsigned i, uint64_t base, uint64_t size)
{
    uint64_t mask = ~(size - 1);
    put(m, 0x10 + 4 * i, 4, (uint32_t)base | 0xc);
    put(m, 0x14 + 4 * i, 4, (uint32_t)(base >> 32));
    m->bar_mask[i] = (uint32_t)mask & ~0xfu;
    m->bar_mask[i + 1] = (uint32_t)(mask >> 32);
}

static void build(void)
{
    n_models = 0;
    slept_us = 0;
    read_outside = false;
    // 00:00.0: a multi-function endpoint with PCIe and MSI-X.
    struct model *a = add(0, 0x1af4, 0x1041, 0x80);
    a->cfg[0x0b] = 2;
    put(a, 0x06, 2, 0x10);
    a->cfg[0x34] = 0x40;
    a->cfg[0x40] = 0x10; // PCIe
    a->cfg[0x41] = 0x60;
    put(a, 0x44, 4, 1u << 28); // FLR
    a->cfg[0x60] = 0x11;       // MSI-X
    a->cfg[0x61] = 0;
    put(a, 0x62, 2, 3);          // four vectors
    put(a, 0x64, 4, 0x1000 | 0); // table in BAR 0
    put(a, 0x68, 4, 0x2000 | 0);
    put(a, 0x10, 4, 0); // BAR 0: 64 KiB, 64-bit
    bar64(a, 0, UINT64_C(0x800000000), 0x10000);
    put(a, 0x18, 4, 0x3001); // BAR 2: I/O, 32 ports
    a->bar_mask[2] = 0xffe0;
    put(a, 0x04, 2, 0x7);
    add(1, 0x1af4, 0x1042, 0x00); // function 1
    // 00:02.0: a bridge to bus 1.
    struct model *b = add(2 << 3, 0x8086, 0x1234, 0x01);
    b->cfg[0x19] = 1;
    b->cfg[0x1a] = 1;
    put(b, 0x20, 2, 0x1000);
    put(b, 0x22, 2, 0x1000);
    put(b, 0x24, 2, 0x0001);
    put(b, 0x26, 2, 0x0001);
    put(b, 0x28, 4, 9);
    put(b, 0x2c, 4, 9);
    add(1 << 8, 0x1b36, 0x000d, 0x00); // 01:00.0
}

static void test_enumerate(void)
{
    build();
    struct pci_function f[8];
    size_t left = 9, n = pci_enumerate(&ops, 2, 0, 1, f, 8, &left);
    CHECK(n == 4 && left == 0 && !read_outside);
    CHECK(f[0].vendor == 0x1af4 && f[0].id == 0x1041 && f[0].class_code == 2);
    CHECK(pci_requester(&f[0]) == 0x20000 && f[0].parent == PCI_NONE);
    CHECK(f[0].bar[0].base == UINT64_C(0x800000000) && f[0].bar[0].size == 0x10000);
    CHECK(f[0].bar[0].flags == (PCI_BAR_64 | PCI_BAR_PREFETCH) && !f[0].bar[1].size);
    CHECK(f[0].bar[2].flags == PCI_BAR_IO && f[0].bar[2].base == 0x3000 && f[0].bar[2].size == 32);
    CHECK(get(&models[0], 0x04, 2) == 0x7); // decode as it was
    CHECK(f[0].express == 0x40 && f[0].flr && f[0].msix == 0x60 && f[0].msix_count == 4);
    CHECK(f[0].msix_table_bar == 0 && f[0].msix_table == 0x1000 && f[0].msix_pba == 0x2000);
    CHECK(f[1].function == 1 && !f[1].express);
    CHECK(f[2].bridge && f[2].secondary == 1);
    CHECK(f[2].window_base[0] == 0x10000000 && f[2].window_end[0] == 0x10100000);
    CHECK(f[2].window_base[1] == UINT64_C(0x900000000));
    CHECK(f[3].bus == 1 && f[3].parent == 2);

    // A bus the MCFG does not decode is never read; a full table says so.
    build();
    CHECK(pci_enumerate(&ops, 0, 0, 0, f, 8, &left) == 3 && !read_outside);
    CHECK(pci_enumerate(&ops, 0, 0, 1, f, 2, &left) == 2 && left == 2);

    // A table past its BAR is not believed; a looping list of capabilities ends.
    build();
    put(&models[0], 0x64, 4, 0x10000);
    models[0].cfg[0x61] = 0x40;
    CHECK(pci_enumerate(&ops, 0, 0, 1, f, 8, nullptr) == 4 && !f[0].msix);
}

static void test_stop(void)
{
    build();
    struct pci_function f[8];
    CHECK(pci_enumerate(&ops, 0, 0, 1, f, 8, nullptr) == 4);
    put(&models[0], 0x62, 2, 0x8003); // MSI-X on
    models[0].pending_ms = 20;
    CHECK(pci_function_stop(&ops, &f[0]) == PCI_STOPPED_RESET);
    CHECK(slept_us >= 120000 && models[0].reset);
    CHECK(get(&models[0], 0x04, 2) == 0x403); // mastering off, INTx off
    CHECK(get(&models[0], 0x14, 4) == 8 && !(get(&models[0], 0x62, 2) & 0x8000));

    // Without a reset: quiet if nothing is outstanding, else unsure.
    CHECK(pci_function_stop(&ops, &f[1]) == PCI_STOPPED_QUIET);
    build();
    CHECK(pci_enumerate(&ops, 0, 0, 1, f, 8, nullptr) == 4);
    f[0].flr = false;
    models[0].pending_ms = 100000;
    CHECK(pci_function_stop(&ops, &f[0]) == PCI_STOPPED_UNSURE);
    build();
    CHECK(pci_enumerate(&ops, 0, 0, 1, f, 8, nullptr) == 4);
    models[0].silent_after_reset = true;
    CHECK(pci_function_stop(&ops, &f[0]) == PCI_STOPPED_UNSURE);

    put(&models[1], 0x04, 2, 0);
    pci_decode(&ops, &f[1]);
    CHECK(get(&models[1], 0x04, 2) == 0x2);
    pci_enable(&ops, &f[1]);
    CHECK((get(&models[1], 0x04, 2) & 0x406) == 0x406);
    pci_master_off(&ops, &f[1]);
    CHECK(!(get(&models[1], 0x04, 2) & 4));
}

// Shutdown's sweep: every function but bridges, drivers or none, one wait shared.
static void test_sweep(void)
{
    build();
    struct pci_function f[8];
    CHECK(pci_enumerate(&ops, 0, 0, 1, f, 8, nullptr) == 4);
    for (unsigned i = 0; i < n_models; i++)
        put(&models[i], 0x04, 2, 0x6);
    models[0].pending_ms = 100;
    size_t swept = 0, bridges = 0;
    slept_us = 0;
    CHECK(pci_sweep(&ops, 0, f, 4, &swept) == 0);
    CHECK(slept_us >= 100000 && slept_us <= 500000);
    for (unsigned i = 0; i < 4; i++) {
        bridges += f[i].bridge;
        struct model *m = model_of(pci_bdf(&f[i]));
        CHECK(!!(get(m, 0x04, 2) & 4) == !pci_sweepable(&f[i]));
    }
    CHECK(bridges && swept == 4 - bridges);

    // One that never drains is counted, and the wait ends.
    models[0].pending_ms = 1000000;
    slept_us = 0;
    CHECK(pci_sweep(&ops, 0, f, 4, &swept) == 1);
    CHECK(slept_us == 500000);
}

int main(void)
{
    test_enumerate();
    test_stop();
    test_sweep();
    return TEST_RESULT();
}
