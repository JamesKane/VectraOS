// SPDX-License-Identifier: BSD-2-Clause
#include <acpi/acpi.h>
#include <rt/string.h>
#include <rt/test.h>
#include <stdlib.h>

// A small made-up firmware: tables laid out in one buffer at a fake address.
#define BASE 0x80000000u
static uint8_t memory[64 * 1024];
static size_t used;
static uint64_t roots[16];
static unsigned n_roots;

static const void *map(void *context, uint64_t phys, size_t len)
{
    (void)context;
    if (phys < BASE || phys - BASE > used || len > used - (phys - BASE))
        return nullptr;
    return memory + (phys - BASE);
}

static void set(uint8_t *p, uint64_t v, unsigned bytes)
{
    for (unsigned i = 0; i < bytes; i++)
        p[i] = (uint8_t)(v >> (8 * i));
}

static void seal(uint8_t *p, size_t n, size_t at)
{
    uint8_t sum = 0;
    p[at] = 0;
    for (size_t i = 0; i < n; i++)
        sum = (uint8_t)(sum + p[i]);
    p[at] = (uint8_t)-sum;
}

static uint8_t *table(const char *signature, uint32_t length, bool in_root)
{
    uint8_t *t = memory + used;
    memcpy(t, signature, 4);
    set(t + 4, length, 4);
    if (in_root)
        roots[n_roots++] = BASE + used;
    used += (length + 15) & ~(size_t)15;
    return t;
}

static uint64_t at(const uint8_t *t)
{
    return BASE + (uint64_t)(t - memory);
}

static uint64_t finish_root(void)
{
    uint8_t *x = table("XSDT", 36 + n_roots * 8, false);
    for (unsigned i = 0; i < n_roots; i++)
        set(x + 36 + 8 * i, roots[i], 8);
    seal(x, 36 + n_roots * 8, 9);
    uint8_t *r = memory + used;
    memcpy(r, "RSD PTR ", 8);
    r[15] = 2;
    set(r + 20, 36, 4);
    set(r + 24, at(x), 8);
    seal(r, 20, 8);
    seal(r, 36, 32);
    used += 48;
    return at(r);
}

static void reset(void)
{
    memset(memory, 0, sizeof memory);
    used = 0;
    n_roots = 0;
}

static struct acpi_platform parsed;

static enum acpi_error parse(uint64_t rsdp, enum acpi_arch arch)
{
    struct acpi_memory m = {.map = map};
    return acpi_parse(&m, rsdp, arch, &parsed);
}

static void test_arm64(void)
{
    reset();
    uint8_t *madt = table("APIC", 44 + 80 * 2 + 24 + 16, true);
    uint8_t *e = madt + 44;
    for (int i = 0; i < 2; i++, e += 80) {
        e[0] = 11;
        e[1] = 80;
        set(e + 12, 1, 4);
        set(e + 68, 0x100u * (unsigned)i, 8);
    }
    e[0] = 12;
    e[1] = 24;
    set(e + 8, 0x08000000, 8);
    e += 24;
    e[0] = 14;
    e[1] = 16;
    set(e + 4, 0x080A0000, 8);
    set(e + 12, 0xF60000, 4);
    seal(madt, 44 + 160 + 40, 9);

    uint8_t *spcr = table("SPCR", 80, true);
    spcr[36] = 0x03; // PL011
    set(spcr + 44, 0x09000000, 8);
    seal(spcr, 80, 9);

    uint8_t *fadt = table("FACP", 148, true);
    set(fadt + 129, 3, 2);
    seal(fadt, 148, 9);

    uint8_t *gtdt = table("GTDT", 96 + 28, true);
    set(gtdt + 88, 1, 4);
    set(gtdt + 92, 96, 4);
    gtdt[96] = 1;
    set(gtdt + 97, 28, 2);
    set(gtdt + 100, 0x16010000, 8);
    set(gtdt + 108, 0x16000000, 8);
    seal(gtdt, 124, 9);

    uint8_t *mcfg = table("MCFG", 44 + 16, true);
    set(mcfg + 44, 0x4010000000, 8);
    mcfg[55] = 255;
    seal(mcfg, 60, 9);

    uint64_t rsdp = finish_root();
    CHECK(parse(rsdp, ACPI_ARM64) == ACPI_OK);
    CHECK(parsed.cpus == 2 && parsed.cpu[0] == 0 && parsed.cpu[1] == 0x100);
    CHECK(parsed.gicd == 0x08000000 && parsed.gicr == 0x080A0000 && parsed.gicr_length == 0xF60000);
    CHECK(parsed.console.kind == ACPI_CONSOLE_PL011 && parsed.console.base == 0x09000000);
    CHECK(parsed.psci && parsed.psci_hvc);
    CHECK(parsed.watchdog_refresh == 0x16010000 && parsed.watchdog_control == 0x16000000);
    CHECK(parsed.ecams == 1 && parsed.ecam[0].base == 0x4010000000 &&
          parsed.ecam[0].last_bus == 255);

    // A damaged table is left out; a damaged MADT is fatal.
    spcr[44] ^= 1;
    CHECK(parse(rsdp, ACPI_ARM64) == ACPI_OK && parsed.console.kind == ACPI_CONSOLE_NONE);
    madt[50] ^= 1;
    CHECK(parse(rsdp, ACPI_ARM64) == ACPI_NO_MADT);
    CHECK(parse(0, ACPI_ARM64) == ACPI_NO_RSDP);
    CHECK(parse(BASE + 1, ACPI_ARM64) == ACPI_NO_RSDP);
}

static void test_amd64(void)
{
    reset();
    uint8_t *madt = table("APIC", 44 + 8 * 3 + 12, true);
    set(madt + 36, 0xFEE00000, 4);
    uint8_t *e = madt + 44;
    for (int i = 0; i < 3; i++, e += 8) {
        e[0] = 0;
        e[1] = 8;
        e[3] = (uint8_t)(i * 2);
        set(e + 4, i < 2 ? 1 : 0, 4); // the third is disabled
    }
    e[0] = 1;
    e[1] = 12;
    set(e + 4, 0xFEC00000, 4);
    seal(madt, 44 + 36, 9);

    uint8_t *dsdt = table("DSDT", 36 + 11, false); // the package ends the table
    static const uint8_t s5[] = {'_', 'S', '5', '_', 0x12, 0x06, 0x04, 0x0A, 0x05, 0x0A, 0x05};
    memcpy(dsdt + 36, s5, sizeof s5);
    seal(dsdt, 47, 9);

    uint8_t *fadt = table("FACP", 148, true);
    set(fadt + 40, at(dsdt), 4);
    set(fadt + 64, 0x604, 4);
    seal(fadt, 148, 9);

    uint8_t *dbg2 = table("DBG2", 44 + 38, true);
    set(dbg2 + 36, 44, 4);
    set(dbg2 + 40, 1, 4);
    uint8_t *d = dbg2 + 44;
    set(d + 1, 38, 2);
    d[3] = 1;
    set(d + 12, 0x8000, 2);
    set(d + 18, 22, 2);
    d[22] = 1; // I/O space
    set(d + 26, 0x3F8, 8);
    seal(dbg2, 82, 9);

    CHECK(parse(finish_root(), ACPI_AMD64) == ACPI_OK);
    CHECK(parsed.cpus == 2 && parsed.cpu[1] == 2);
    CHECK(parsed.lapic == 0xFEE00000 && parsed.ioapic == 0xFEC00000);
    CHECK(parsed.pm1a_control == 0x604 && parsed.has_s5 && parsed.s5_type == 5);
    CHECK(parsed.console.kind == ACPI_CONSOLE_16550_PIO && parsed.console.base == 0x3F8);
}

// Damaged tables must never read outside the fake memory or loop for ever. The
// buffers are exact allocations so the sanitizer sees an overrun.
static void test_fuzz(void)
{
    reset();
    uint8_t *madt = table("APIC", 44 + 16, true);
    madt[44] = 14;
    madt[45] = 16;
    seal(madt, 60, 9);
    uint64_t rsdp = finish_root();
    static uint8_t clean[sizeof memory];
    memcpy(clean, memory, used);
    srand(1);
    for (int round = 0; round < 20000; round++) {
        memcpy(memory, clean, used);
        for (int k = 0; k < 4; k++)
            memory[(size_t)rand() % used] = (uint8_t)rand();
        // Half the time, repair the checksums so the parsers are reached.
        if (round & 1) {
            uint32_t length = (uint32_t)madt[4] | (uint32_t)madt[5] << 8;
            if (length >= 36 && length <= 60)
                seal(madt, length, 9);
        }
        parse(rsdp, round & 2 ? ACPI_ARM64 : ACPI_AMD64);
    }
}

static void mapping(uint8_t *m, uint32_t input, uint32_t more, uint32_t output, uint32_t to,
                    uint32_t flags)
{
    set(m, input, 4);
    set(m + 4, more, 4);
    set(m + 8, output, 4);
    set(m + 12, to, 4);
    set(m + 16, flags, 4);
}

static void test_iort(void)
{
    reset();
    // A header, the root complex, the unit it maps to, a named component and a
    // reserved range.
    uint32_t rc = 48, smmu = rc + 56, named = smmu + 88, rmr = named + 52, its = rmr + 68,
             length = its + 24;
    uint8_t *t = table("IORT", length, false);
    set(t + 36, 5, 4);
    set(t + 40, rc, 4);
    uint8_t *n = t + rc;
    n[0] = 2;
    set(n + 1, 56, 2);
    set(n + 8, 1, 4);
    set(n + 12, 36, 4);
    set(n + 28, 1, 4); // segment 1
    mapping(n + 36, 0x100, 0xff, 0x2000, smmu, 0);
    n = t + smmu;
    n[0] = 4;
    set(n + 1, 88, 2);
    set(n + 8, 1, 4);
    set(n + 12, 68, 4);
    mapping(n + 68, 0x2000, 0xff, 0x40, its, 0);
    set(n + 16, 0x09050000, 8);
    set(n + 44, 106, 4);
    set(n + 52, 109, 4);
    n = t + named;
    n[0] = 1;
    set(n + 1, 52, 2);
    set(n + 8, 1, 4);
    set(n + 12, 32, 4);
    memcpy(n + 29, "\\D0", 4);
    mapping(n + 32, 0, 0, 0x3000, smmu, 1);
    n = t + rmr;
    n[0] = 6;
    set(n + 1, 68, 2);
    set(n + 8, 1, 4);
    set(n + 12, 28, 4);
    set(n + 16, 5 << 2, 4); // cached
    set(n + 20, 1, 4);
    set(n + 24, 48, 4);
    mapping(n + 28, 0, 0, 7, smmu, 1);
    set(n + 48, 0x88000000, 8);
    set(n + 56, 0x200000, 8);
    n = t + its;
    set(n + 1, 24, 2);
    seal(t, length, 9);

    static struct iort out;
    CHECK(acpi_parse_iort(t, length, &out) && !out.incomplete);
    CHECK(out.smmus == 1 && out.smmu[0].base == 0x09050000 && out.smmu[0].reserved);
    CHECK(!out.smmu[0].older && out.smmu[0].span == 0x20000);
    CHECK(out.msis == 1 && out.msi[0].first == 0x10100 && out.msi[0].count == 0x100);
    CHECK(out.msi[0].device == 0x40);
    CHECK(out.smmu[0].event_gsiv == 106 && out.smmu[0].gerror_gsiv == 109);
    CHECK(out.smmu[0].max_sid == 0x3000);
    CHECK(out.maps == 1 && out.map[0].first == 0x10100 && out.map[0].count == 0x100);
    CHECK(out.map[0].sid == 0x2000 && out.map[0].smmu == 0);
    CHECK(out.nameds == 1 && strcmp(out.named[0].name, "\\D0") == 0);
    CHECK(out.named[0].sids == 1 && out.named[0].sid[0] == 0x3000);
    CHECK(!out.smmu[0].reserved_unread && out.reserveds == 1);
    CHECK(out.reserved[0].base == 0x88000000 && out.reserved[0].length == 0x200000);
    CHECK(out.reserved[0].sid == 7 && out.reserved[0].smmu == 0 && out.reserved[0].attributes == 5);
    CHECK(!acpi_parse_iort(t, length - 1, &out));

    // A range that cannot be read: nothing behind the unit may be changed.
    set(t + rmr + 24, 60, 4);
    seal(t, length, 9);
    CHECK(acpi_parse_iort(t, length, &out) && out.smmu[0].reserved && out.smmu[0].reserved_unread);
    set(t + rmr + 24, 48, 4);
    // Nor behind any unit, when a node was not reached that may have named one.
    set(t + 36, 6, 4);
    seal(t, length, 9);
    CHECK(acpi_parse_iort(t, length, &out) && out.incomplete && out.smmu[0].reserved_unread);
    set(t + 36, 5, 4);

    // An older unit is one still: what is behind it is not unconfined.
    t[smmu] = 3;
    set(t + smmu + 24, 0x10000, 8);
    seal(t, length, 9);
    CHECK(acpi_parse_iort(t, length, &out) && out.smmus == 1 && out.smmu[0].older);
    CHECK(out.smmu[0].span == 0x10000 && out.maps == 1);
    t[smmu] = 4;
    seal(t, length, 9);

    // Damaged: nothing outside the table is read, and the walk ends.
    uint8_t *clean = malloc(length), *exact = malloc(length);
    memcpy(clean, t, length);
    srand(2);
    for (int round = 0; round < 20000; round++) {
        memcpy(exact, clean, length);
        for (int k = 0; k < 4; k++)
            exact[36 + (size_t)rand() % (length - 36)] = (uint8_t)rand();
        seal(exact, length, 9);
        (void)acpi_parse_iort(exact, length, &out);
    }
    free(clean);
    free(exact);
}

// As many named components as the Sky1 has, each with a stream of its own.
static void test_iort_named(void)
{
    enum { COUNT = 14 };
    reset();
    uint32_t smmu = 48, first = smmu + 68, length = first + COUNT * 52;
    uint8_t *t = table("IORT", length, false);
    set(t + 36, COUNT + 1, 4);
    set(t + 40, smmu, 4);
    uint8_t *n = t + smmu;
    n[0] = 4;
    set(n + 1, 68, 2);
    set(n + 16, 0x0b1b0000, 8);
    for (uint32_t i = 0; i < COUNT; i++) {
        n = t + first + i * 52;
        n[0] = 1;
        set(n + 1, 52, 2);
        set(n + 8, 1, 4);
        set(n + 12, 32, 4);
        memcpy(n + 29, "\\D", 2);
        n[31] = (uint8_t)('A' + i);
        mapping(n + 32, 0, 0, 0x100 + i, smmu, 1);
    }
    seal(t, length, 9);
    static struct iort out;
    CHECK(acpi_parse_iort(t, length, &out) && !out.incomplete);
    CHECK(out.nameds == COUNT && out.named[COUNT - 1].sids == 1);
    CHECK(out.named[COUNT - 1].sid[0] == 0x100 + COUNT - 1);
    CHECK(out.smmu[0].max_sid == 0x100 + COUNT - 1);
}

int main(void)
{
    test_iort();
    test_iort_named();
    test_arm64();
    test_amd64();
    test_fuzz();
    return TEST_RESULT();
}
