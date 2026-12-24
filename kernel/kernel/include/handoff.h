// What a loader leaves for the kernel (assembly and C): at layout_base + 0x10000, 8-byte words.
//   0 magic, 1 uart base, 2 PSCI conduit (0 hvc, 1 smc), 3 core count, 4 watchdog control frame, 5 watchdog offset ticks
//   (0: none armed), 6 watchdog refresh frame, 7 counter frequency (informative), 8 GICD base, 9 GICR range base, 16.. MPIDR of core i, masked to
//   0xff00ffffff (the dense index, boot core 0, is the position in this list).
//   10 bootfs physical address (0: none; page aligned, wherever the loader found room; the kernel maps it read-only), 11 its size in bytes,
//   12 the range table's physical address, 13 its entry count. The table is sorted, non-overlapping 24-byte entries
//   { u64 base, u64 size, u32 type, u32 0 } covering the machine's memory as the firmware map left it: type 1 is free RAM (the kernel uses all of it, wherever it is, and says at boot what it could not), 9 the
//   kernel's own (its layout, LAYOUT_BYTES from layout_base), 11 bootfs, any other the loader's reserved or device memory.
//   14 the ACPI RSDP's physical address (0: none; the tables are firmware's memory, which the kernel does not map yet: devmgr reads them),
//   15 the kernel command line's physical address (0: none): a NUL-terminated string at layout_base + 0x10200, at most 3839 bytes, its
//   trailing white space dropped, in the kernel's mapped RAM.
//   32 the boot framebuffer's physical address (0: none), 33 its size in bytes, 34 width | height << 32 (pixels), 35 stride (pixels a line) | format << 32 (1 RGBX, 2 BGRX, 3 bit masks: not supported here).
//   40 the I/O port of the ACPI PM1a control register and 41 the value that powers the machine off (SLP_TYPa of _S5_, SLP_EN); 0: none (a hardware-reduced
//   machine, as arm64's: PSCI).
//   42 the firmware's clock when the loader read it, seconds since 1970-01-01 UTC (0: none) and 43 the counter at that read.
//   44 the count of warm boots (0 from a loader; the kernel's warm boot adds one), 45 the GIC ITS's base (arm64, the MADT's first; 0: none, and no message interrupts).
//   46 the IORT's root complex mappings' physical address (arm64; 0: no IORT, or none in it, and the ITS DeviceID is the requester id), always
//   layout_base + 0x7f000, after the range table's room, and 47 their count, at most 128: four words each, segment | single << 32 | reaches << 33
//   (the run's ITS group lists word 45's ITS), input base | last << 32, output base | the group's first ITS id << 32, 0 (kernel/core/MessageIds.swift).
//   48 the MCFG's allocations' physical address (0: no MCFG), always layout_base + 0x7e000, between the range table's room (which ends there)
//   and the IORT's page, and 49 their count, at most 64: two words each, the ECAM base and segment | start bus << 16 | end bus << 24
//   (kernel/core/Ecam.swift: a window on a bus no allocation decodes is refused).
//   50 to 53 32 random bytes for the kernel's generator (core/Random.swift), 54 their count (0: none, 32), 55 who drew them (1 the loader, from the
//   firmware's EFI_RNG_PROTOCOL; 2 the previous kernel, for a warm boot); the kernel clears them once read.
//   Words 56 to 63 are free; the loader writes 0 to every word below the command line.
// layout_base is the start of the kernel's layout, a symbol of its link (arch/*/link.ld): the kernel finds it from its own position.
//
// The kernel's layout, from layout_base: 0x10000 this handoff, to 0x80000; 0x80000 the image with its .bss, at most to 0x7f0000; 0x7f0000 the panic
// record (src/PanicRecord.swift). Nothing else is at a fixed address.
#pragma once
#define LAYOUT_BYTES 0x800000
#define HANDOFF_AT 0x10000                      // from layout_base
#define HANDOFF_MAGIC 0x31524f4e48544100        // "\0ATHNOR1" little-endian
