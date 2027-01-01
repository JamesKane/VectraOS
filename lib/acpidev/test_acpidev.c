// SPDX-License-Identifier: BSD-2-Clause
// Against lib/aml's fixtures and, where they are present, the board's own
// tables, which are the vendor's and are not committed.
#include <acpidev/acpidev.h>
#include <aml/aml.h>
#include <rt/string.h>
#include <rt/test.h>
#include <stdlib.h>
#include "../aml/fixtures/fixtures.h"

#define KEEP (3u << 20)
#define TEMP (1u << 20)

static uint8_t answer[ACPIDEV_BYTES];

static struct aml *fresh(void **memory)
{
    *memory = malloc(KEEP + TEMP);
    const struct aml_host host = {};
    return aml_new(&host, *memory, KEEP, (uint8_t *)*memory + KEEP, TEMP);
}

static const struct acpidev_record *record(const char *path)
{
    const struct acpidev_record *r = nullptr;
    while ((r = acpidev_next(answer, r)))
        if (!strcmp(r->path, path))
            return r;
    return nullptr;
}

static bool says(const struct acpidev_record *r, const char *line)
{
    size_t n = strlen(line);
    for (size_t i = 0; i + n <= r->property_bytes; i++)
        if (!memcmp(acpidev_properties(r) + i, line, n))
            return true;
    return false;
}

static void fixtures(void)
{
    void *memory;
    struct aml *a = fresh(&memory);
    CHECK(aml_load(a, fixture_dsdt, sizeof fixture_dsdt) == AML_OK);
    size_t n = acpidev_gather(a, true, answer, sizeof answer);
    CHECK(n && acpidev_check(answer, n));
    const struct acpidev_header *h = (const void *)answer;
    CHECK(h->flags == ACPIDEV_COMPLETE);

    const struct acpidev_record *pci0 = record("\\_SB.PCI0");
    CHECK(pci0);
    if (pci0) {
        CHECK(!strcmp(pci0->hid, "PNP0A08") && !strcmp(pci0->cid[0], "PNP0A03"));
        CHECK(pci0->flags & ACPIDEV_HOST && pci0->flags & ACPIDEV_STATUS_UNKNOWN);
        CHECK(pci0->flags & ACPIDEV_COHERENT && pci0->bbn == 0xc0 && pci0->seg == 0);
        CHECK(pci0->resources == 3);
        const struct acpidev_resource *res = acpidev_resources(pci0);
        CHECK(res[0].kind == ACPIDEV_BUS && res[0].base == 0xc0 && res[0].length == 0x40);
        CHECK(res[1].kind == ACPIDEV_MEMORY && res[1].base == 0x60000000 &&
              res[1].length == 0x20000000 && res[1].translation == 0 &&
              res[1].flags & ACPIDEV_PRODUCED);
        CHECK(res[2].base == UINT64_C(0x1800000000) && res[2].length == UINT64_C(0x400000000));
    }
    const struct acpidev_record *pci1 = record("\\_SB.PCI1");
    CHECK(pci1);
    if (pci1) {
        CHECK(!strcmp(pci1->uid, "1") && pci1->resources == 3);
        const struct acpidev_resource *res = acpidev_resources(pci1);
        CHECK(res[0].base == 0x11000000);
        CHECK(res[1].kind == ACPIDEV_IRQ && res[1].base == 0x1b7 && res[1].flags & ACPIDEV_LEVEL);
        CHECK(res[2].base == 0x0b010000 && res[2].length == 0x1000);
        CHECK(says(pci1, "compatible 'vectra,fixture'\n"));
        CHECK(says(pci1, "count 0x5\n"));
        CHECK(says(pci1, "later \\_SB.LATE\n"));
        CHECK(says(pci1, "never ?\n"));
        CHECK(says(pci1, "list (0x1 'two' \\_SB.PCI0)\n"));
    }
    const struct acpidev_record *ec = record("\\_SB.EC0");
    CHECK(ec && ec->flags & ACPIDEV_STATUS_UNKNOWN);

    // Too small for all of them: what is there is sound, and says so.
    size_t small = acpidev_gather(a, true, answer, sizeof(struct acpidev_header) + 300);
    CHECK(acpidev_check(answer, small) && h->flags & ACPIDEV_TRUNCATED);
    free(memory);
}

// What devmgr is handed is not trusted.
static void spoiled(void)
{
    void *memory;
    struct aml *a = fresh(&memory);
    CHECK(aml_load(a, fixture_dsdt, sizeof fixture_dsdt) == AML_OK);
    size_t n = acpidev_gather(a, true, answer, sizeof answer);
    static uint8_t copy[ACPIDEV_BYTES];
    for (size_t at = 0; at < n; at++) {
        memcpy(copy, answer, n);
        copy[at] = 0xff;
        if (!acpidev_check(copy, n))
            continue;
        const struct acpidev_record *r = nullptr;
        unsigned count = 0;
        while ((r = acpidev_next(copy, r))) {
            count++;
            CHECK(strlen(r->path) < sizeof r->path);
        }
        CHECK(count <= ACPIDEV_RECORDS);
    }
    for (size_t cut = 0; cut < n; cut += 7)
        CHECK(!acpidev_check(answer, cut));
    free(memory);
}

static uint8_t *slurp(const char *path, size_t *size)
{
    FILE *f = fopen(path, "rb");
    if (!f)
        return nullptr;
    uint8_t *data = malloc(1u << 20);
    *size = fread(data, 1, 1u << 20, f);
    fclose(f);
    return data;
}

// The Orange Pi 6 Plus: four decoded host bridges and one that is not, their
// windows, and no _DSD lost to a forward reference.
static void board(void)
{
    static const char *const name[] = {"DSDT", "SSDT1", "SSDT2"};
    void *memory;
    struct aml *a = fresh(&memory);
    uint8_t *table[3] = {};
    for (unsigned i = 0; i < 3; i++) {
        char path[128];
        snprintf(path, sizeof path, ".cache/acpi/orangepi-6-plus/%s", name[i]);
        size_t size = 0;
        table[i] = slurp(path, &size);
        if (!table[i]) {
            printf("acpidev: the board's tables are not in .cache/acpi: skipped\n");
            goto out;
        }
        CHECK(aml_load(a, table[i], size) == AML_OK);
    }
    CHECK(aml_first_skip(a) == AML_OK);
    size_t n = acpidev_gather(a, true, answer, sizeof answer);
    CHECK(acpidev_check(answer, n));
    const struct acpidev_header *h = (const void *)answer;
    CHECK(h->flags == ACPIDEV_COMPLETE);
    static const uint32_t bbn[5] = {0xc0, 0x90, 0x60, 0x30, 0};
    static const uint64_t low[5] = {0x60000000, 0x50000000, 0x40000000, 0x38000000, 0x30000000};
    unsigned hosts = 0, with_dsd = 0;
    const struct acpidev_record *r = nullptr;
    while ((r = acpidev_next(answer, r))) {
        with_dsd += r->property_bytes != 0;
        if (!(r->flags & ACPIDEV_HOST))
            continue;
        CHECK(hosts < 5 && r->bbn == bbn[hosts] && r->seg == 0);
        unsigned memory_windows = 0;
        for (unsigned i = 0; i < r->resources; i++) {
            const struct acpidev_resource *x = &acpidev_resources(r)[i];
            CHECK(!x->translation);
            if (x->kind == ACPIDEV_MEMORY && !memory_windows++)
                CHECK(hosts < 5 && x->base == low[hosts]);
        }
        CHECK(memory_windows == 2);
        hosts++;
    }
    CHECK(hosts == 5);
    printf("acpidev: the board: %u records, %u with properties, %zu bytes\n", h->count, with_dsd,
           n);
out:
    for (unsigned i = 0; i < 3; i++)
        free(table[i]);
    free(memory);
}

int main(void)
{
    fixtures();
    spoiled();
    board();
    return TEST_RESULT();
}
