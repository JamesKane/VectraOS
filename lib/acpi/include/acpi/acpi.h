// SPDX-License-Identifier: BSD-2-Clause
// The one ACPI table reader (platform §3.8). It takes what is needed before user
// space: processors, interrupt controllers, console, watchdog, power. Every
// table is untrusted: lengths are capped and loops are bounded.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define ACPI_CPUS_MAX 256
#define ACPI_ECAM_MAX 64
#define ACPI_AML_MAX 16

enum acpi_arch {
    ACPI_ARM64,
    ACPI_AMD64,
};

// How the reader reaches physical memory: null if [phys, phys + len) is not
// readable. The pointer stays valid.
struct acpi_memory {
    const void *(*map)(void *context, uint64_t phys, size_t len);
    void *context;
};

enum acpi_console_kind : uint32_t {
    ACPI_CONSOLE_NONE,
    ACPI_CONSOLE_PL011,
    ACPI_CONSOLE_16550_MMIO,
    ACPI_CONSOLE_16550_PIO,
};

struct acpi_console {
    enum acpi_console_kind kind;
    uint64_t base;
    uint8_t stride, width; // bytes between registers, and per access
};

struct acpi_ecam {
    uint64_t base;
    uint16_t segment;
    uint8_t first_bus, last_bus;
};

struct acpi_platform {
    // Processors that may be started: MPIDR (arm64) or APIC id (amd64).
    uint64_t cpu[ACPI_CPUS_MAX];
    uint32_t cpus, cpus_left_out;

    // arm64
    uint64_t gicd;
    uint64_t gicr, gicr_length;
    uint64_t its;
    bool psci, psci_hvc;
    uint64_t watchdog_control, watchdog_refresh; // SBSA frames, 0 if none

    // amd64
    uint64_t lapic, ioapic;
    uint32_t ioapic_gsi_base;
    uint16_t pm1a_control, s5_type;
    bool has_s5;

    struct acpi_console console;
    struct acpi_ecam ecam[ACPI_ECAM_MAX];
    uint32_t ecams;
    // Of the MCFG: what board this is, for facts firmware does not say.
    char oem[6], oem_table[8];
    uint64_t iort; // physical address, 0 if none
    uint32_t iort_length;

    // The definition blocks, for the AML interpreter: the DSDT first (its
    // length 0 if there is none), then the SSDTs as the XSDT lists them.
    struct {
        uint64_t base;
        uint32_t length;
    } aml[ACPI_AML_MAX];
    uint32_t amls; // 1 + the SSDTs
    bool aml_left_out;
};

enum acpi_error {
    ACPI_OK,
    ACPI_NO_RSDP,
    ACPI_NO_ROOT,
    ACPI_NO_MADT,
};

// Fills *out. A missing or damaged optional table leaves its fields zero; the
// errors are for what nothing can run without.
enum acpi_error acpi_parse(const struct acpi_memory *m, uint64_t rsdp, enum acpi_arch arch,
                           struct acpi_platform *out);

// ---- IORT: what is behind which SMMUv3 (platform §3.8; M04-2 §4.1) ----

#define IORT_SMMUS 8
#define IORT_MAPS 32
#define IORT_NAMED 32 // the Sky1 has 14
#define IORT_SIDS 8
#define IORT_RESERVED 32 // a range and a stream id each

struct iort_smmu {
    uint64_t base, span;              // of its registers
    bool older;                       // an SMMUv1 or v2: nothing here drives it
    uint32_t event_gsiv, gerror_gsiv; // 0: none wired
    uint32_t max_sid;                 // the highest routed here
    bool reserved;                    // an RMR node names a range behind it
    // Not every such range is in `reserved`: nothing may change what firmware
    // set up behind this unit.
    bool reserved_unread;
};

// One stream id behind smmu must stay able to reach [base, base + length)
// (an RMR node). attributes: the node's memory type, 0 to 3 a device's, 4 not
// cached, else cached.
struct iort_reserved {
    uint64_t base, length;
    uint32_t sid, smmu, attributes;
};

// PCI requesters [first, first + count) (segment<<16 | bdf) reach smmu as
// stream ids from sid.
struct iort_map {
    uint32_t first, count, sid, smmu;
};

struct iort_named {
    char name[64];
    uint32_t sid[IORT_SIDS];
    uint32_t sids, smmu;
};

// PCI requesters [first, first + count) raise messages at the ITS as device ids
// from device, through a unit or straight.
struct iort_msi {
    uint32_t first, count, device;
};

struct iort {
    struct iort_msi msi[IORT_MAPS];
    uint32_t msis;
    struct iort_smmu smmu[IORT_SMMUS];
    struct iort_map map[IORT_MAPS];
    struct iort_named named[IORT_NAMED];
    struct iort_reserved reserved[IORT_RESERVED];
    uint32_t smmus, maps, nameds, reserveds;
    // Something did not fit or did not parse: what is missing here may be
    // behind a unit, so no device can be called unconfined.
    bool incomplete;
};

// table: the whole IORT, length bytes. False if it is not one.
bool acpi_parse_iort(const void *table, size_t length, struct iort *out);
