// SPDX-License-Identifier: BSD-2-Clause
// M06-1 §4.3's rule for a host bridge's windows.
#include <acpidev/acpidev.h>
#include <devrec/devrec.h>
#include <rt/string.h>
#include <rt/test.h>

#define ECAM UINT64_C(0x20000000)
#define MB (UINT64_C(1) << 20)

static struct {
    struct acpidev_header h;
    struct {
        struct acpidev_record r;
        struct acpidev_resource res[3];
    } host[2];
} answer;

static const struct devrec_alloc alloc[2] = {
    {0, 0x00, 0x2f, {ECAM, 48 * MB}},
    {0, 0x30, 0x4f, {ECAM + 48 * MB, 32 * MB}},
};

static struct pci_function functions[2];

static void host_bridge(unsigned i, uint32_t bbn, uint64_t buses, uint64_t low, uint64_t high)
{
    answer.host[i].r = (struct acpidev_record){.length = sizeof answer.host[i],
                                               .flags = ACPIDEV_HOST,
                                               .hid = "PNP0A08",
                                               .bbn = bbn,
                                               .resources = 3};
    answer.host[i].res[0] =
        (struct acpidev_resource){.kind = ACPIDEV_BUS, .base = bbn, .length = buses};
    answer.host[i].res[1] =
        (struct acpidev_resource){.kind = ACPIDEV_MEMORY, .base = low, .length = 256 * MB};
    answer.host[i].res[2] =
        (struct acpidev_resource){.kind = ACPIDEV_MEMORY, .base = high, .length = 1024 * MB};
}

static void build(void)
{
    answer.h = (struct acpidev_header){
        .magic = ACPIDEV_MAGIC, .count = 2, .flags = ACPIDEV_COMPLETE, .bytes = sizeof answer};
    host_bridge(0, 0x00, 0x30, 0x40000000, UINT64_C(0x1000000000));
    host_bridge(1, 0x30, 0x20, 0x50000000, UINT64_C(0x1400000000));
    memset(functions, 0, sizeof functions);
    // A bridge on the first bus, and a device of the second with a BAR.
    functions[0].parent = functions[1].parent = PCI_NONE;
    functions[0].bridge = true;
    functions[0].window_base[0] = 0x40000000;
    functions[0].window_end[0] = 0x40100000;
    functions[1].bus = 0x30;
    functions[1].bar[0] = (struct pci_bar){.base = 0x50000000, .size = 0x4000};
}

static bool known(struct devrec_host *host, size_t *hosts)
{
    return !devrec_host_windows(&answer, alloc, 2, 0, functions, 2, host, 2, hosts);
}

static bool covered(const struct vx_range *r, size_t n, uint64_t at)
{
    for (size_t i = 0; i < n; i++)
        if (at >= r[i].base && at - r[i].base < r[i].length)
            return true;
    return false;
}

int main(void)
{
    struct devrec_host host[2];
    size_t hosts = 0;
    build();
    CHECK(acpidev_check(&answer, sizeof answer));
    CHECK(known(host, &hosts) && hosts == 2 && host[1].window[0].base == 0x50000000);

    struct vx_range out[16];
    size_t n = devrec_known_excluded(&answer, alloc, 2, 0, functions, 2, out, 16);
    // Both allocations' windows and BARs, and config space; not the rest of the
    // low 4 GiB.
    CHECK(covered(out, n, 0x40000000) && covered(out, n, 0x50000000) &&
          covered(out, n, ECAM + 60 * MB) && covered(out, n, UINT64_C(0x1400000000)));
    CHECK(!covered(out, n, 0x1000) && !covered(out, n, 0x80000000));
    // Full: ranges are joined, and nothing is left out.
    n = devrec_known_excluded(&answer, alloc, 2, 0, functions, 2, out, 2);
    CHECK(n <= 2 && covered(out, n, 0x50000000) && covered(out, n, UINT64_C(0x1400000000)));

    CHECK(devrec_host_windows(nullptr, alloc, 2, 0, functions, 2, host, 2, &hosts) && !hosts);
    build(), answer.h.flags = 0;
    CHECK(!known(host, &hosts));
    build(), answer.h.flags |= ACPIDEV_HOST_LOST;
    CHECK(!known(host, &hosts));
    build(), answer.host[1].r.bbn = 0x40; // none for an allocation
    CHECK(!known(host, &hosts));
    build(), answer.host[1].r.bbn = 0x00; // two for one
    CHECK(!known(host, &hosts));
    build(), answer.host[0].res[1].translation = 0x1000;
    CHECK(!known(host, &hosts));
    build(), answer.host[0].res[1].length = 0;
    CHECK(!known(host, &hosts));
    build(), answer.host[0].res[2].base = UINT64_MAX - 16;
    CHECK(!known(host, &hosts));
    build(), answer.host[0].res[0].length = 0x100;
    CHECK(!known(host, &hosts));
    build(), answer.host[0].r.flags |= ACPIDEV_CRS_FAILED;
    CHECK(!known(host, &hosts));
    build(), functions[0].window_end[0] = UINT64_C(0x60000000);
    CHECK(!known(host, &hosts));

    // A root-bus BAR outside its host's windows is nobody's to give.
    build();
    CHECK(known(host, &hosts));
    const struct vx_range ecam[2] = {alloc[0].ecam, alloc[1].ecam};
    const struct devrec_bus bus = {functions, 2, ecam, 2, 4096, 0, host, hosts};
    struct devrec_grant g;
    CHECK(devrec_grant(&bus, 1, alloc[1].ecam.base, 1, &g) && !g.refused_bars);
    functions[1].bar[0].base = 0x90000000;
    CHECK(devrec_grant(&bus, 1, alloc[1].ecam.base, 1, &g) && g.refused_bars == 1);
    return TEST_RESULT();
}
