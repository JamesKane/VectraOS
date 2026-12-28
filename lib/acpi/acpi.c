// SPDX-License-Identifier: BSD-2-Clause
#include <acpi/acpi.h>
#include <rt/string.h>
#include <stdckdint.h>

#define TABLE_MAX (1u << 20)
#define ROOT_ENTRIES_MAX 128
#define HEADER 36

struct table {
    const uint8_t *data;
    uint32_t length;
    uint64_t phys;
};

static uint64_t le(const uint8_t *p, unsigned bytes)
{
    uint64_t v = 0;
    for (unsigned i = 0; i < bytes; i++)
        v |= (uint64_t)p[i] << (8 * i);
    return v;
}

// A field of the table, or 0 when the table is too short to hold it.
static uint64_t field(const struct table *t, uint32_t at, unsigned bytes)
{
    if (at > t->length || bytes > t->length - at)
        return 0;
    return le(t->data + at, bytes);
}

static bool sums_to_zero(const uint8_t *p, size_t n)
{
    uint8_t sum = 0;
    for (size_t i = 0; i < n; i++)
        sum = (uint8_t)(sum + p[i]);
    return sum == 0;
}

static bool open_table(const struct acpi_memory *m, uint64_t phys, const char *signature,
                       struct table *t)
{
    if (!phys)
        return false;
    const uint8_t *head = m->map(m->context, phys, HEADER);
    if (!head || (signature && memcmp(head, signature, 4) != 0))
        return false;
    uint32_t length = (uint32_t)le(head + 4, 4);
    if (length < HEADER || length > TABLE_MAX)
        return false;
    const uint8_t *all = m->map(m->context, phys, length);
    if (!all || !sums_to_zero(all, length))
        return false;
    *t = (struct table){.data = all, .length = length, .phys = phys};
    return true;
}

static void add_cpu(struct acpi_platform *out, uint64_t id)
{
    for (uint32_t i = 0; i < out->cpus; i++) {
        if (out->cpu[i] == id)
            return;
    }
    if (out->cpus < ACPI_CPUS_MAX)
        out->cpu[out->cpus++] = id;
    else
        out->cpus_left_out++;
}

static void parse_madt(const struct table *t, enum acpi_arch arch, struct acpi_platform *out)
{
    if (arch == ACPI_AMD64)
        out->lapic = field(t, 36, 4);
    // Entries: type, length, body. A zero or overrunning length ends the walk.
    for (uint32_t at = 44; at + 2 <= t->length;) {
        uint8_t type = t->data[at], length = t->data[at + 1];
        if (length < 2 || length > t->length - at)
            break;
        struct table e = {.data = t->data + at, .length = length};
        if (arch == ACPI_AMD64) {
            switch (type) {
            case 0: // local APIC: enabled or online capable
                if (field(&e, 4, 4) & 3)
                    add_cpu(out, field(&e, 3, 1));
                break;
            case 9: // x2APIC
                if (field(&e, 8, 4) & 3)
                    add_cpu(out, field(&e, 4, 4));
                break;
            case 1:
                if (!out->ioapic) {
                    out->ioapic = field(&e, 4, 4);
                    out->ioapic_gsi_base = (uint32_t)field(&e, 8, 4);
                }
                break;
            case 5:
                if (length >= 12)
                    out->lapic = field(&e, 4, 8);
                break;
            default:
                break;
            }
        } else {
            switch (type) {
            case 11: // GICC
                if (field(&e, 12, 4) & 1)
                    add_cpu(out, field(&e, 68, 8) & 0xFF00FFFFFF);
                if (!out->gicr && field(&e, 60, 8))
                    out->gicr = field(&e, 60, 8); // per-processor redistributor
                break;
            case 12: // GICD
                out->gicd = field(&e, 8, 8);
                break;
            case 14: // GICR region
                if (length >= 16) {
                    out->gicr = field(&e, 4, 8);
                    out->gicr_length = field(&e, 12, 4);
                }
                break;
            case 15: // ITS
                if (!out->its)
                    out->its = field(&e, 8, 8);
                break;
            default:
                break;
            }
        }
        at += length;
    }
}

// A generic address structure: space (0 memory, 1 I/O), width, offset, access size, address.
static bool console_from_gas(const struct table *t, uint32_t gas, uint32_t interface_type,
                             struct acpi_console *out)
{
    uint8_t space = (uint8_t)field(t, gas, 1);
    uint8_t access = (uint8_t)field(t, gas + 3, 1);
    uint64_t address = field(t, gas + 4, 8);
    if (!address || space > 1)
        return false;
    struct acpi_console c = {.base = address, .width = 1, .stride = 1};
    if (access >= 1 && access <= 4)
        c.width = c.stride = (uint8_t)(1u << (access - 1));
    switch (interface_type) {
    case 0x00: // 16550
    case 0x01: // 16450
    case 0x12: // 16550 with a generic address
        if (space == 1) {
            c.kind = ACPI_CONSOLE_16550_PIO;
        } else {
            c.kind = ACPI_CONSOLE_16550_MMIO;
            // A register width of 32 bits means registers 4 bytes apart.
            if (field(t, gas + 1, 1) == 32)
                c.stride = 4;
        }
        break;
    case 0x03: // PL011
    case 0x0E: // SBSA generic
        if (space != 0)
            return false;
        c.kind = ACPI_CONSOLE_PL011;
        c.width = c.stride = 4;
        break;
    default:
        return false;
    }
    *out = c;
    return true;
}

static void parse_dbg2(const struct table *t, struct acpi_console *out)
{
    uint32_t at = (uint32_t)field(t, 36, 4), count = (uint32_t)field(t, 40, 4);
    for (uint32_t i = 0; i < count && i < 8 && at + 22 <= t->length; i++) {
        uint16_t length = (uint16_t)field(t, at + 1, 2);
        if (length < 22 || length > t->length - at)
            return;
        struct table d = {.data = t->data + at, .length = length};
        uint16_t type = (uint16_t)field(&d, 12, 2), subtype = (uint16_t)field(&d, 14, 2);
        uint16_t gas = (uint16_t)field(&d, 18, 2);
        if (type == 0x8000 && field(&d, 3, 1) >= 1 && console_from_gas(&d, gas, subtype, out))
            return;
        at += length;
    }
}

static void parse_fadt(const struct table *t, const struct acpi_memory *m, enum acpi_arch arch,
                       struct acpi_platform *out)
{
    if (arch == ACPI_ARM64) {
        uint16_t flags = (uint16_t)field(t, 129, 2);
        out->psci = flags & 1;
        out->psci_hvc = flags & 2;
        return;
    }
    uint64_t pm1a = field(t, 64, 4);
    out->pm1a_control = pm1a <= 0xFFFF ? (uint16_t)pm1a : 0;

    // \_S5 in the DSDT: a name followed by a package of byte values. Only that
    // shape is read; there is no AML interpreter here.
    uint64_t dsdt_at = field(t, 140, 8) ? field(t, 140, 8) : field(t, 40, 4);
    struct table dsdt;
    if (!open_table(m, dsdt_at, "DSDT", &dsdt))
        return;
    for (uint32_t at = HEADER; at + 12 < dsdt.length; at++) {
        if (memcmp(dsdt.data + at, "_S5_", 4) != 0 || dsdt.data[at + 4] != 0x12)
            continue;
        uint32_t p = at + 5;
        p += 1u + (dsdt.data[p] >> 6); // PkgLength
        p += 1;                        // element count
        if (p + 2 > dsdt.length)
            return;
        uint8_t v = dsdt.data[p];
        if (v == 0x0A) // BytePrefix
            v = dsdt.data[p + 1];
        out->s5_type = v;
        out->has_s5 = true;
        return;
    }
}

static void parse_gtdt(const struct table *t, struct acpi_platform *out)
{
    uint32_t count = (uint32_t)field(t, 88, 4), at = (uint32_t)field(t, 92, 4);
    for (uint32_t i = 0; i < count && i < 16 && at >= HEADER && at + 4 <= t->length; i++) {
        uint16_t length = (uint16_t)field(t, at + 1, 2);
        if (length < 4 || length > t->length - at)
            return;
        if (t->data[at] == 1 && length >= 28) { // SBSA watchdog
            struct table w = {.data = t->data + at, .length = length};
            out->watchdog_refresh = field(&w, 4, 8);
            out->watchdog_control = field(&w, 12, 8);
            return;
        }
        at += length;
    }
}

static void parse_mcfg(const struct table *t, struct acpi_platform *out)
{
    for (uint32_t at = 44; at + 16 <= t->length && out->ecams < ACPI_ECAM_MAX; at += 16) {
        struct acpi_ecam e = {
            .base = field(t, at, 8),
            .segment = (uint16_t)field(t, at + 8, 2),
            .first_bus = (uint8_t)field(t, at + 10, 1),
            .last_bus = (uint8_t)field(t, at + 11, 1),
        };
        if (e.base && e.first_bus <= e.last_bus)
            out->ecam[out->ecams++] = e;
    }
}

enum acpi_error acpi_parse(const struct acpi_memory *m, uint64_t rsdp, enum acpi_arch arch,
                           struct acpi_platform *out)
{
    memset(out, 0, sizeof *out);
    const uint8_t *r = rsdp ? m->map(m->context, rsdp, 36) : nullptr;
    if (!r || memcmp(r, "RSD PTR ", 8) != 0 || !sums_to_zero(r, 20) || r[15] < 2 ||
        !sums_to_zero(r, 36))
        return ACPI_NO_RSDP;

    struct table root;
    if (!open_table(m, le(r + 24, 8), "XSDT", &root))
        return ACPI_NO_ROOT;

    bool madt = false, dbg2 = false;
    struct table spcr = {0};
    uint32_t entries = (root.length - HEADER) / 8;
    for (uint32_t i = 0; i < entries && i < ROOT_ENTRIES_MAX; i++) {
        uint64_t at = field(&root, HEADER + i * 8, 8);
        struct table t;
        if (!open_table(m, at, nullptr, &t))
            continue;
        if (memcmp(t.data, "APIC", 4) == 0) {
            parse_madt(&t, arch, out);
            madt = true;
        } else if (memcmp(t.data, "DBG2", 4) == 0) {
            parse_dbg2(&t, &out->console);
            dbg2 = out->console.kind != ACPI_CONSOLE_NONE;
        } else if (memcmp(t.data, "SPCR", 4) == 0) {
            spcr = t;
        } else if (memcmp(t.data, "FACP", 4) == 0) {
            parse_fadt(&t, m, arch, out);
        } else if (memcmp(t.data, "GTDT", 4) == 0 && arch == ACPI_ARM64) {
            parse_gtdt(&t, out);
        } else if (memcmp(t.data, "MCFG", 4) == 0) {
            parse_mcfg(&t, out);
        } else if (memcmp(t.data, "IORT", 4) == 0) {
            out->iort = t.phys;
            out->iort_length = t.length;
        }
    }
    // DBG2 before SPCR (platform §3.3): the Sky1 names its console there.
    if (!dbg2 && spcr.data)
        console_from_gas(&spcr, 40, (uint32_t)field(&spcr, 36, 1), &out->console);
    return madt && out->cpus ? ACPI_OK : ACPI_NO_MADT;
}
