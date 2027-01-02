// SPDX-License-Identifier: BSD-2-Clause
#include <devrec/devrec.h>
#include <rt/string.h>
#include <rt/test.h>

static char scratch[8][512];
static struct devrec records[8];
static size_t n_records;

static bool parse(const char *text)
{
    struct devrec_error error;
    bool ok = devrec_parse(&records[n_records], text, strlen(text), scratch[n_records], &error);
    n_records += ok;
    return ok;
}

static bool refused(const char *text)
{
    struct devrec d;
    char s[512];
    struct devrec_error error = {};
    return !devrec_parse(&d, text, strlen(text), s, &error) && error.why;
}

static void test_records(void)
{
    n_records = 0;
    CHECK(parse("driver virtio-blk\nclass block\ndescribe 'a disk'\n"
                "match pci 1af4:1042\nmatch pci 1af4:1001\ndma-bits 64\npriority 20\n"));
    CHECK(records[0].rules == 2 && records[0].dma_bits == 64 && !strcmp(records[0].cls, "block"));
    CHECK(parse("driver any-disk\nclass block\nmatch pci-class 01.00\nfallback\n"));
    CHECK(parse("driver nvme\nclass block\nmatch pci-class 01.08.02\nmatch acpi PNP0C02\n"));
    CHECK(parse("driver ahci\nclass block\nmatch pci-class 01.06\n"));
    CHECK(parse("leave host-bridge\nmatch pci-class 06.00\nreason 'nothing to drive'\n"));
    CHECK(records[4].leave && records[4].describe);
    CHECK(refused("driver x\nclass block\n"));
    CHECK(refused("driver x\nmatch pci 1af4:1042\n"));
    CHECK(refused("class block\nmatch pci 1af4:1042\n"));
    CHECK(refused("driver x\nclass block\nmatch pci 1AF4:1042\n"));
    CHECK(refused("driver x\nclass block\nmatch pci 1af4\n"));
    CHECK(refused("driver x\nclass block\nmatch pci-class 1.0\n"));
    CHECK(refused("driver x\nclass block\nmatch usb 1\n"));
    CHECK(refused("driver x\nclass block\nmatch pci 1af4:1042\nwat 1\n"));
    CHECK(refused("driver a/b\nclass block\nmatch pci 1af4:1042\n"));
    CHECK(refused("driver x\ndriver y\nclass block\nmatch pci 1af4:1042\n"));
    CHECK(refused("driver x\nclass block\nmatch pci 1af4:1042\ndma-bits 65\n"));
    CHECK(devrec_clash(records, n_records) == -1);

    struct pci_function f = {.vendor = 0x1af4, .id = 0x1042, .class_code = 1};
    struct devrec_match m = devrec_match(records, n_records, &f);
    CHECK(m.kind == DEVREC_BOUND && m.record == 0); // the id over a fallback class
    f.id = 0x9999;
    m = devrec_match(records, n_records, &f);
    CHECK(m.kind == DEVREC_BOUND && m.record == 1); // only the fallback
    f.subclass = 8;
    f.progif = 2;
    CHECK(devrec_match(records, n_records, &f).record == 2);
    f.progif = 1;
    CHECK(devrec_match(records, n_records, &f).kind == DEVREC_NONE);
    f.class_code = 6;
    f.subclass = 0;
    CHECK(devrec_match(records, n_records, &f).kind == DEVREC_LEFT);

    CHECK(parse("driver other\nclass block\nmatch pci-class 01.06\n"));
    CHECK(devrec_clash(records, n_records) == 5);
    f.class_code = 1;
    f.subclass = 6;
    m = devrec_match(records, n_records, &f);
    CHECK(m.kind == DEVREC_AMBIGUOUS && m.record == 3 && m.other == 5);
}

#define PAGE 4096u
#define ECAM UINT64_C(0x4000000000)
#define BAR0 UINT64_C(0x8000000000)

static struct pci_function functions[3];
static const struct vx_range ecam[1] = {{ECAM, 0x10000000}};
static const struct devrec_bus bus = {functions, 3, ecam, 1, PAGE, 0, nullptr, 0};

static void build(void)
{
    memset(functions, 0, sizeof functions);
    for (unsigned i = 0; i < 3; i++)
        functions[i].parent = PCI_NONE;
    struct pci_function *f = &functions[0];
    f->device = 1;
    f->msix = 0x60;
    f->msix_count = 4;
    f->msix_table_bar = f->msix_pba_bar = 1;
    f->msix_pba = 0x800;
    f->bar[1] = (struct pci_bar){0x10000000, PAGE, 0};
    f->bar[4] = (struct pci_bar){BAR0, 0x4000, PCI_BAR_64};
    functions[1].device = 2;
    functions[1].bar[0] = (struct pci_bar){0x10002000, 0x100, 0};
    functions[2].device = 3;
}

static bool granted(const struct devrec_grant *g, uint64_t base, uint64_t length)
{
    for (unsigned i = 0; i < g->windows; i++)
        if (g->window[i].base < base + length && base < g->window[i].base + g->window[i].length)
            return true;
    return false;
}

static void test_grant(void)
{
    struct devrec_grant g;
    build();
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 2, &g));
    CHECK(g.vectors == 2 && g.table_address == 0x10000000 && g.identity.requester == 8);
    CHECK(g.windows == 2 && !strcmp(g.window[0].name, "config") && g.window[0].read_only);
    CHECK(g.window[0].length == PAGE);
    CHECK(!strcmp(g.window[1].name, "bar4") && g.window[1].base == BAR0 &&
          g.window[1].length == 0x4000 && !g.window[1].read_only);
    CHECK(!granted(&g, 0x10000000, PAGE)); // the table's page stays with devmgr

    // A table in the middle of a BAR splits it.
    build();
    functions[0].msix_table_bar = functions[0].msix_pba_bar = 4;
    functions[0].msix_table = 0x1000;
    functions[0].msix_pba = 0x2000;
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 8, &g));
    CHECK(g.vectors == 4 && g.windows == 4 && g.window[2].index == 0 && g.window[3].index == 3);
    CHECK(!granted(&g, BAR0 + 0x1000, 0x2000) && granted(&g, BAR0, PAGE));

    // A BAR sharing a page with another's, or over config space, is withheld.
    build();
    functions[0].bar[2] = (struct pci_bar){0x10002800, 0x100, 0};
    functions[0].bar[3] = (struct pci_bar){ECAM + 0x10000, 0x1000, 0};
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 1, &g));
    CHECK(g.refused_bars == (1u << 2 | 1u << 3) && !granted(&g, 0x10002000, PAGE));
    CHECK(!granted(&g, ECAM + 0x10000, PAGE));

    // Nor is another's page written for the table.
    build();
    functions[1].bar[0] = (struct pci_bar){0x10000000, 0x100, 0};
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 1, &g) && !g.vectors);
    CHECK(!granted(&g, 0x10000000, PAGE) && g.refused_bars == 1u << 1);

    // A wrapping or absurd BAR is no range; a large page cannot hold config apart.
    build();
    functions[0].bar[4] = (struct pci_bar){UINT64_MAX - 0xfff, 0x2000, 0};
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 1, &g) && g.refused_bars == 1u << 4);
    struct devrec_bus big = bus;
    big.page_size = 16384;
    CHECK(!devrec_grant(&big, 0, ECAM + 0x9000, 1, &g));
}

static void test_reach(void)
{
    struct devrec_grant g;
    // A table BAR that is I/O, or unassigned: no address of it is ever written.
    build();
    functions[0].bar[1] = (struct pci_bar){0x3000, 0x100, PCI_BAR_IO};
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 1, &g) && !g.vectors && !g.tables);
    build();
    functions[0].bar[1] = (struct pci_bar){0, 0x4000, 0};
    functions[0].msix_table = 0x2000;
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 1, &g) && !g.vectors && !g.table_address);
    CHECK(g.refused_bars == 1u << 1);

    // Pending bits in a BAR that is not the function's: the table stays kept,
    // and there are no vectors.
    build();
    functions[0].msix_pba_bar = 2;
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 1, &g) && !g.vectors && g.tables == 1);
    CHECK(!granted(&g, 0x10000000, PAGE));

    // Behind a bridge, a BAR outside its windows is someone else's addresses.
    build();
    functions[0].parent = 2;
    functions[2].bridge = true;
    functions[2].window_base[0] = 0x10000000;
    functions[2].window_end[0] = 0x10100000;
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 1, &g));
    CHECK(g.vectors == 1 && g.refused_bars == 1u << 4 && !granted(&g, BAR0, PAGE));
    // As is one the bridge above the bridge does not pass on.
    functions[2].parent = 1;
    functions[1].bridge = true;
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 1, &g) && !g.vectors);
    CHECK(g.refused_bars == (1u << 1 | 1u << 4));

    // A size not to be believed still occupies its page, and is not granted.
    build();
    functions[1].bar[1] = (struct pci_bar){BAR0 + 0x800, 0, PCI_BAR_BAD};
    CHECK(devrec_grant(&bus, 0, ECAM + 0x8000, 1, &g) && g.refused_bars == 1u << 4);
    CHECK(devrec_excluded(functions, 3, 0, (struct vx_range[4]){}, 4) == 2);

    // Functions left out of the table: nothing is granted.
    build();
    struct devrec_bus full = bus;
    full.left_out = 1;
    CHECK(!devrec_grant(&full, 0, ECAM + 0x8000, 1, &g));
}

static void test_excluded(void)
{
    struct vx_range r[4];
    build();
    CHECK(devrec_excluded(functions, 3, 0, r, 4) == 2);
    CHECK(r[0].base == 0 && r[0].length == UINT64_C(0x100000000));
    CHECK(r[1].base == BAR0 && r[1].length == 0x4000);
    CHECK(devrec_excluded(functions, 3, 1, r, 4) == 1);

    // Too many ranges: the nearest are joined, and every one stays covered.
    memset(functions, 0, sizeof functions);
    static const uint64_t at[6] = {0x900000000, 0x200000000, 0x800000000,
                                   0x210000000, 0xfffff000,  0x400000000};
    for (unsigned i = 0; i < 6; i++)
        functions[i / 4].bar[i % 4] = (struct pci_bar){at[i], 0x2000, 0};
    size_t n = devrec_excluded(functions, 3, 0, r, 4);
    CHECK(n >= 2 && n <= 4);
    for (unsigned i = 0; i < 6; i++) {
        bool covered = false;
        for (size_t k = 0; k < n; k++)
            covered |= r[k].base <= at[i] && at[i] + 0x2000 <= r[k].base + r[k].length;
        CHECK(covered);
    }
    for (size_t k = 1; k < n; k++)
        CHECK(r[k].base > r[k - 1].base + r[k - 1].length);
}

static void test_platform(void)
{
    const struct pci_function nvme = {.class_code = 1, .subclass = 8, .progif = 2};
    const struct pci_function nic = {.class_code = 2};
    CHECK(devrec_ordered("CIXTEK", "SKY1EDK2", &nvme));
    CHECK(!devrec_ordered("CIXTEK", "SKY1EDK2", &nic));
    CHECK(!devrec_ordered("BOCHS ", "BXPC    ", &nvme));
}

int main(void)
{
    test_platform();
    test_records();
    test_grant();
    test_reach();
    test_excluded();
    return TEST_RESULT();
}
