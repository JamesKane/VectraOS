// SPDX-License-Identifier: BSD-2-Clause
// The one ACPI table reader (platform §3.8). It takes what is needed before user
// space: processors, interrupt controllers, console, watchdog, power. Every
// table is untrusted: lengths are capped and loops are bounded.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define ACPI_CPUS_MAX 256
#define ACPI_ECAM_MAX 64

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
    uint64_t iort; // physical address, 0 if none
    uint32_t iort_length;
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
