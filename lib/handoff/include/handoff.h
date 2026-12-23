// What the loader's parts pass each other, and the memory ranges it leaves the kernel.
//
// The kernel reads its handoff as 8-byte words (kernel-athanor/kernel/include/handoff.h); its word 12 points at an array
// of croi_mem_range_t, so that struct and the CROI_MEM_* numbers are an ABI between two separately built images. The UART and
// the framebuffer are the loader's own records of what firmware described.
//
// C because the layout is that ABI. Enum constants rather than macros so Swift imports them.

#pragma once

#include <stdint.h>

// Physical memory range types. The kernel compares the numbers (core/Hardware.swift); 10 and 12 to 14 are not used.
enum : uint32_t {
  CROI_MEM_FREE = 1,          // usable RAM
  CROI_MEM_RESERVED,          // never touch
  CROI_MEM_ACPI_RECLAIM,      // ACPI tables; usable once parsed
  CROI_MEM_ACPI_NVS,          // firmware-owned, preserve
  CROI_MEM_FIRMWARE_RUNTIME,  // UEFI runtime services code/data, preserve
  CROI_MEM_MMIO,              // device memory described by firmware
  CROI_MEM_PERSISTENT,        // NVDIMM-style persistent memory
  CROI_MEM_UNUSABLE,          // RAM with errors
  CROI_MEM_KERNEL = 9,        // the kernel's layout: image, handoff, panic record
  CROI_MEM_BOOTFS = 11,       // the boot filesystem image
};

typedef struct {
  uint64_t base;
  uint64_t size;
  uint32_t type;   // CROI_MEM_*
  uint32_t reserved;
} croi_mem_range_t;

// Early console UART.
enum : uint32_t {
  CROI_UART_NONE = 0,
  CROI_UART_NS16550_PIO,   // x86 I/O ports; base is the port number
  CROI_UART_NS16550_MMIO,  // registers at base + (index << reg_shift)
  CROI_UART_PL011,         // Arm PL011 / SBSA generic UART
};

typedef struct {
  uint32_t kind;          // CROI_UART_*
  uint32_t reg_shift;     // NS16550_MMIO register stride, log2 bytes
  uint32_t access_width;  // MMIO access size in bytes (1 or 4)
  uint32_t reserved;
  uint64_t base;
} croi_uart_t;

// Boot framebuffer pixel formats (from UEFI GOP).
enum : uint32_t {
  CROI_PIXEL_NONE = 0,  // no linear framebuffer
  CROI_PIXEL_RGBX8888,  // byte 0 red, 1 green, 2 blue, 3 unused
  CROI_PIXEL_BGRX8888,  // byte 0 blue, 1 green, 2 red, 3 unused
  CROI_PIXEL_BITMASK,   // 32-bit pixels described by the masks
};

typedef struct {
  uint64_t base;    // physical
  uint64_t size;    // bytes
  uint32_t width;   // pixels
  uint32_t height;
  uint32_t stride;  // pixels per scan line
  uint32_t format;  // CROI_PIXEL_*
  uint32_t red_mask, green_mask, blue_mask, reserved_mask;  // CROI_PIXEL_BITMASK
} croi_framebuffer_t;

static_assert(sizeof(croi_mem_range_t) == 24);
static_assert(sizeof(croi_uart_t) == 24);
static_assert(sizeof(croi_framebuffer_t) == 48);
