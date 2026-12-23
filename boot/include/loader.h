// C-visible entry points of the loader: the Swift loader body (implemented
// with `@c @implementation`) and the per-arch assembly in arch/<arch>/.

#pragma once

#include "efi.h"

// Loader body (Loader/Main.swift), called by efi_main in entry.c.
EFI_STATUS croi_loader_main(EFI_HANDLE _Nullable image, EFI_SYSTEM_TABLE *_Nonnull system_table);

// Nonzero if the CPU state the firmware left is one the loader can't hand
// off from (5-level paging on amd64; EL3 on arm64). Codes are per arch.
uint64_t croi_arch_unsupported(void);

// The CPU's identification words that Baseline.swift checks against the
// arch's baseline: amd64 CPUID 1's ECX, 7.0's EBX, 0xD.1's EAX and the
// highest basic leaf; arm64 ID_AA64ISAR0_EL1, ID_AA64ISAR1_EL1 and
// ID_AA64PFR0_EL1; rv64 mvendorid, marchid and mimpid from SBI (its ISA
// strings are in the RHCT).
void croi_arch_cpu_ids(uint64_t ids[_Nonnull 4]);

// Clean and invalidate data cache lines covering [addr, addr+size) to the
// point of coherency. No-op where caches are coherent with page walks/fetch.
void croi_arch_clean_dcache(uint64_t addr, uint64_t size);

#if defined(__aarch64__)
// boot/arch/arm64/enter_flat.S: the boot CPU's MPIDR_EL1, CNTFRQ_EL0, a 32-bit device
// register read and write, and the entry that runs a kernel flat (MMU and caches off, at the level firmware used).
uint64_t croi_arch_mpidr(void);
uint64_t croi_arch_cntfrq(void);
uint32_t croi_arch_mmio_read32(uint64_t addr);
void croi_arch_mmio_write32(uint64_t addr, uint32_t value);
[[noreturn]] void croi_arch_enter_flat(uint64_t entry);
#endif
#if defined(__x86_64__)
// boot/arch/amd64/enter_flat.S: the boot CPU's initial APIC id (named as arm64's MPIDR so the caller reads
// alike), 32-bit memory-mapped register access, port I/O, and the flat entry (interrupts off, rdi = 0).
uint64_t croi_arch_mpidr(void);
uint32_t croi_arch_mmio_read32(uint64_t addr);
void croi_arch_mmio_write32(uint64_t addr, uint32_t value);
void croi_arch_outb(uint16_t port, uint8_t value);
uint8_t croi_arch_inb(uint16_t port);
[[noreturn]] void croi_arch_enter_flat(uint64_t entry);
#endif

// The free-running counter (TSC, CNTVCT_EL0, time).
uint64_t croi_arch_counter(void);
