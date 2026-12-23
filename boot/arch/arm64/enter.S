// What the loader asks of an arm64 CPU before it enters the kernel
// (enter_flat.S). Assembly because Swift can't read these registers or
// clean a cache line; see loader.h for the contracts.

.section .text.croi_arch, "ax", %progbits

// The current EL if it is not EL1 or EL2, which the kernel's entry takes,
// else 0.
.globl croi_arch_unsupported
.type croi_arch_unsupported, %function
croi_arch_unsupported:
    mrs     x0, CurrentEL
    lsr     x0, x0, #2
    sub     x1, x0, #1
    cmp     x1, #1
    csel    x0, xzr, x0, ls         // EL1 or EL2 -> 0
    ret
.size croi_arch_unsupported, . - croi_arch_unsupported

.globl croi_arch_counter
.type croi_arch_counter, %function
croi_arch_counter:
    isb
    mrs     x0, cntvct_el0
    ret
.size croi_arch_counter, . - croi_arch_counter

// void croi_arch_clean_dcache(addr=x0, size=x1)
.globl croi_arch_clean_dcache
.type croi_arch_clean_dcache, %function
croi_arch_clean_dcache:
    mrs     x3, ctr_el0
    ubfx    x3, x3, #16, #4         // DminLine: log2(words per line)
    mov     x2, #4
    lsl     x2, x2, x3              // line size in bytes
    add     x1, x0, x1
    sub     x3, x2, #1
    bic     x0, x0, x3
1:  dc      civac, x0
    add     x0, x0, x2
    cmp     x0, x1
    b.lo    1b
    dsb     sy
    ret
.size croi_arch_clean_dcache, . - croi_arch_clean_dcache

// void croi_arch_cpu_ids(uint64_t ids[4]=x0): ID_AA64ISAR0_EL1,
// ID_AA64ISAR1_EL1 and ID_AA64PFR0_EL1.
.globl croi_arch_cpu_ids
.type croi_arch_cpu_ids, %function
croi_arch_cpu_ids:
    mrs     x1, id_aa64isar0_el1
    mrs     x2, id_aa64isar1_el1
    mrs     x3, id_aa64pfr0_el1
    stp     x1, x2, [x0]
    stp     x3, xzr, [x0, #16]
    ret
.size croi_arch_cpu_ids, . - croi_arch_cpu_ids
