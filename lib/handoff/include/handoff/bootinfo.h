// SPDX-License-Identifier: BSD-2-Clause
// The one record the boot stage gives the kernel (platform §3.3). Boot stage
// and kernel come from the same slot and compile this same header; a kernel
// given a record whose size or stamp it does not expect stops.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define BOOTINFO_MAGIC UINT64_C(0x31544F4F425856) // "VXBOOT1"
#define BOOTINFO_CPUS 256
#define BOOTINFO_ECAMS 64
#define BOOTINFO_KEPT 8

// The kernel region: 8 MiB, 2 MiB aligned, within one GiB (kernel §3.12).
// The last 64 KiB hold the panic record (kernel §4.5): no boot clears them.
#define KERNEL_REGION_PANIC_SIZE 0x10000
#define KERNEL_REGION_PANIC (KERNEL_REGION_SIZE - KERNEL_REGION_PANIC_SIZE)
#define KERNEL_REGION_SIZE (UINT64_C(8) << 20)
#define KERNEL_REGION_BOOTINFO 0x10000
#define KERNEL_REGION_RANGES 0x20000
#define KERNEL_REGION_IMAGE 0x80000

// Where the kernel region appears once the kernel runs.
#define KERNEL_BASE_ARM64 UINT64_C(0xFFFFFFC000000000)
#define KERNEL_BASE_AMD64 UINT64_C(0xFFFFFFFF80000000)

// How far the arm64 kernel's direct map reaches: the half of its addresses
// below the kernel region. It must not be given memory from past it.
#define DIRECT_REACH_ARM64 (UINT64_C(256) << 30)

enum memory_kind : uint32_t {
    MEMORY_FREE,
    MEMORY_RESERVED,
    MEMORY_ACPI_RECLAIM,
    MEMORY_ACPI_NVS,
    MEMORY_FIRMWARE_RUNTIME,
    MEMORY_MMIO,
    MEMORY_PERSISTENT,
    MEMORY_UNUSABLE,
    MEMORY_KERNEL,
    MEMORY_BOOTFS, // the images handed to the kernel
    // An IOMMU unit may still be reading it: no kernel allocates it, whether or
    // not it takes the unit over (M04-2 §4.8).
    MEMORY_KEPT,
};

struct memory_range {
    uint64_t base, size;
    enum memory_kind kind;
    uint32_t reserved;
};

enum console_kind : uint32_t {
    CONSOLE_NONE,
    CONSOLE_PL011,
    CONSOLE_16550_MMIO,
    CONSOLE_16550_PIO,
};

struct boot_span {
    uint64_t address, size;
};

// What a kernel left for a unit with reserved streams, which the next one
// adopts: a header, a stream table's first level (or the whole of a linear
// one), its second level (empty for a linear one) and two banks of reserved
// domains.
enum kept_part : uint32_t {
    KEPT_HEADER,
    KEPT_TABLE,
    KEPT_TABLES,
    KEPT_BANKS,
    KEPT_PARTS,
};

struct boot_kept {
    uint64_t unit; // its registers' base
    struct boot_span span[KEPT_PARTS];
};

struct bootinfo {
    uint64_t magic;
    uint32_t size, arch;
    uint64_t stamp;

    uint64_t ranges; // struct memory_range[range_count], sorted
    uint32_t range_count, reserved0;
    uint64_t kernel_region, kernel_image_size;

    struct boot_span bootfs, command_line, node_files;

    uint64_t rsdp;
    struct {
        uint64_t base;
        uint16_t segment;
        uint8_t first_bus, last_bus;
        uint32_t reserved;
    } ecam[BOOTINFO_ECAMS];
    uint32_t ecams, reserved1;
    struct {
        uint64_t base, size;
        uint32_t width, height, stride, format; // 1 BGRX, 2 RGBX
    } framebuffer;
    struct boot_span iort;

    struct {
        enum console_kind kind;
        uint32_t stride, width, reserved;
        uint64_t base;
    } console;

    uint64_t counter_hz, utc_seconds, counter_at_utc;
    uint32_t entropy_bytes, reserved2;
    uint8_t entropy[32];

    uint32_t slot, trial, warm_boots, reserved3;
    uint8_t boot_partition[16];
    uint64_t loader_build;

    uint64_t cpu[BOOTINFO_CPUS]; // boot core first: MPIDR or APIC id
    uint32_t cpus, cpus_left_out;

    // arm64
    uint64_t gicd, gicr, gicr_length, its;
    uint64_t watchdog_control, watchdog_refresh;
    uint32_t psci_hvc, has_psci;
    // amd64
    uint64_t lapic, ioapic;
    uint32_t pm1a_control, s5_type;
    uint64_t start_page; // two pages below 1 MiB, for starting cores
    uint32_t ioapic_gsi_base, reserved4;

    // Made by a kernel, carried by each warm boot; none from a boot stage.
    struct boot_kept kept[BOOTINFO_KEPT];
    uint32_t kepts, reserved5;
};
static_assert(sizeof(struct bootinfo) < KERNEL_REGION_RANGES - KERNEL_REGION_BOOTINFO);
static_assert(offsetof(struct bootinfo, ranges) == 24);
