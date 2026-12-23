// What the loader asks of an rv64 CPU. No kernel here runs on rv64, so no
// build uses this file: the entry and the hart's id wait for one
// (docs/boards/orangepi-rv2/README.md). Assembly because Swift can't make
// an SBI call or read `time`; see loader.h for the contracts.

.section .text.croi_arch, "ax", %progbits

.globl croi_arch_unsupported
.type croi_arch_unsupported, %function
croi_arch_unsupported:
    li      a0, 0
    ret
.size croi_arch_unsupported, . - croi_arch_unsupported

.globl croi_arch_counter
.type croi_arch_counter, %function
croi_arch_counter:
    rdtime  a0
    ret
.size croi_arch_counter, . - croi_arch_counter

// Data caches are coherent with page walks; fence.i covers instructions.
.globl croi_arch_clean_dcache
.type croi_arch_clean_dcache, %function
croi_arch_clean_dcache:
    ret
.size croi_arch_clean_dcache, . - croi_arch_clean_dcache

// The extensions come from the RHCT's ISA strings; what S-mode can learn
// of the core is its IDs, from SBI's base extension (0x10): mvendorid,
// marchid and mimpid (functions 4-6), 0 where the call fails. SBI keeps
// every register but a0 and a1.
.globl croi_arch_cpu_ids
.type croi_arch_cpu_ids, %function
croi_arch_cpu_ids:
    mv      t0, a0
    li      a7, 0x10
    li      t1, 4
1:  mv      a6, t1
    ecall
    beqz    a0, 2f
    li      a1, 0
2:  sd      a1, 0(t0)
    addi    t0, t0, 8
    addi    t1, t1, 1
    li      t2, 7
    bltu    t1, t2, 1b
    sd      zero, 0(t0)
    ret
.size croi_arch_cpu_ids, . - croi_arch_cpu_ids
