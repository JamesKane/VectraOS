// Kernel entry, AArch64: QEMU virt via -kernel (EL1) or a UEFI stub on a board (EL2); MMU off, caches off.
// Written for Athanor; the shape (boot stack, tables as static data, one entry for every core)
// follows ../VectraOS/kernel/arch/arm64/start.S, which needs VectraOS's loader and handoff and
// so is not copied.
//
// Every core enters at _start (the boot core from QEMU, the others from PSCI CPU_ON with the same
// entry). Atomics need Normal cacheable memory (exclusives are not defined on Device memory), so
// the MMU is turned on before any Swift runs: one identity map with 1 GiB blocks
// (see l1_table).

#define MAX_CORES 16
#define STACK_SIZE 0x4000

#include "handoff.h"
// (RAM_BASE, USER_PA and the handoff words: include/handoff.h.) Without a handoff (QEMU -kernel) the core index is
// MPIDR's Aff0 and the platform is QEMU virt's.

.section .text.boot, "ax", %progbits
.globl _start
.type _start, %function
_start:
    msr     daifset, #0xf
    mrs     x9, CurrentEL
    lsr     x9, x9, #2
    cmp     x9, #2
    b.ne    .Lat_el1

    // --- EL2 (UEFI hands over there, and PSCI CPU_ON starts the other cores there): nothing of ours runs at EL2, so
    // turn its traps off and drop to EL1. The sequence is VectraOS's (../VectraOS/boot/arch/arm64/enter.S), kept as is
    // except that EL1 starts at .Lat_el1 here, with the MMU already off.
    mrs     x9, sctlr_el2
    ldr     x10, =((1 << 0) | (1 << 2) | (1 << 12) | (1 << 19))   // M, C, I, WXN
    bic     x9, x9, x10
    msr     sctlr_el2, x9
    isb
    mov     x9, #(1 << 31)                   // HCR_EL2.RW: EL1 is AArch64; everything else clear (E2H, TGE off)
    movk    x9, #0x300, lsl #32              // API | APK: pointer authentication untrapped
    msr     hcr_el2, x9
    isb
    mov     x9, #3                           // CNTHCTL_EL2: EL1 may use the physical counter and timer
    msr     cnthctl_el2, x9
    msr     cntvoff_el2, xzr
    mov     x9, #0x22ff                      // CPTR_EL2: trap none of FP/SIMD, SVE, SME (TZ, TSM are RES1 where absent)
    mrs     x10, id_aa64pfr0_el1
    ubfx    x10, x10, #32, #4
    cbnz    x10, 11f
    orr     x9, x9, #(1 << 8)
11: mrs     x10, id_aa64pfr1_el1
    ubfx    x10, x10, #24, #4
    cbnz    x10, 12f
    orr     x9, x9, #(1 << 12)
12: msr     cptr_el2, x9
    isb
    mrs     x10, id_aa64pfr0_el1
    ubfx    x10, x10, #32, #4
    cbz     x10, 13f
    mov     x9, #0xf
    msr     S3_4_C1_C2_0, x9                 // ZCR_EL2: the longest vectors
13: mrs     x10, id_aa64pfr1_el1
    ubfx    x10, x10, #24, #4
    cbz     x10, 16f
    mov     x9, #0xf
    mrs     x10, S3_0_C0_C4_5                // ID_AA64SMFR0_EL1
    tbz     x10, #63, 14f
    orr     x9, x9, #(1 << 31)               // FA64
14: ubfx    x10, x10, #56, #4
    cbz     x10, 15f
    orr     x9, x9, #(1 << 30)               // EZT0
15: msr     S3_4_C1_C2_6, x9                 // SMCR_EL2
16: msr     hstr_el2, xzr
    msr     vttbr_el2, xzr
    mrs     x9, midr_el1
    msr     vpidr_el2, x9
    mrs     x9, mpidr_el1
    msr     vmpidr_el2, x9
    mov     x10, xzr                         // MDCR_EL2.HPMN = PMCR_EL0.N: EL1 may use every PMU counter
    mrs     x9, id_aa64dfr0_el1
    ubfx    x9, x9, #8, #4
    cbz     x9, 17f
    cmp     x9, #0xf
    b.eq    17f
    mrs     x10, pmcr_el0
    ubfx    x10, x10, #11, #5
17: msr     mdcr_el2, x10
    mrs     x9, id_aa64pfr0_el1              // GICv3 system registers usable from EL1
    ubfx    x9, x9, #24, #4
    cbz     x9, 18f
    mrs     x9, ICC_SRE_EL2
    orr     x9, x9, #1
    orr     x9, x9, #8
    msr     ICC_SRE_EL2, x9
    isb
    msr     ICH_HCR_EL2, xzr
18: ldr     x9, =0x30d00800                  // SCTLR_EL1: RES1 bits, MMU and caches off
    msr     sctlr_el1, x9
    mov     x9, #0x3c5                       // SPSR: EL1h, DAIF masked
    msr     spsr_el2, x9
    adr     x9, .Lat_el1
    msr     elr_el2, x9
    isb
    eret

.Lat_el1:
    // The core's index (dense, the boot core 0), kept in TPIDR_EL1 for arch_core_index.
    ldr     x9, =HANDOFF
    ldr     x10, [x9]
    ldr     x11, =HANDOFF_MAGIC
    cmp     x10, x11
    b.ne    .Lplain
    mrs     x12, mpidr_el1
    ldr     x13, =0xff00ffffff
    and     x12, x12, x13
    ldr     x14, [x9, #24]
    mov     x1, xzr
    add     x15, x9, #128
.Lfind:
    cmp     x1, x14
    b.hs    park
    ldr     x16, [x15, x1, lsl #3]
    cmp     x16, x12
    b.eq    .Lindexed
    add     x1, x1, #1
    b       .Lfind
.Lplain:
    mrs     x1, mpidr_el1
    and     x1, x1, #0xff                    // QEMU virt numbers cpus by Aff0
.Lindexed:
    msr     tpidr_el1, x1
    cmp     x1, #MAX_CORES
    b.hs    park
    adrp    x2, boot_stacks_end
    add     x2, x2, :lo12:boot_stacks_end
    mov     x3, #STACK_SIZE
    msub    x2, x1, x3, x2                   // sp = end - index * STACK_SIZE
    mov     sp, x2
    mov     x29, xzr
    mov     x30, xzr

    cbnz    x1, 2f                           // the boot core zeroes .bss (the others wait for it in Swift)
    adrp    x4, __bss_start
    add     x4, x4, :lo12:__bss_start
    adrp    x5, __bss_end
    add     x5, x5, :lo12:__bss_end
1:  cmp     x4, x5
    b.hs    2f
    str     xzr, [x4], #8
    b       1b
2:
    // FP/SIMD: enabled (the Swift is built without it, but the compiler may still touch the registers)
    mov     x4, #(3 << 20)
    msr     cpacr_el1, x4
    mov     x4, #2                           // CNTKCTL_EL1.EL0VCTEN: EL0 may read the counter, on every core
    msr     cntkctl_el1, x4
    msr     mdscr_el1, xzr                   // no software step, breakpoint or watchpoint left on by firmware: its reset value is unknown, and EL0 would take them
    adrp    x4, vectors
    add     x4, x4, :lo12:vectors
    msr     vbar_el1, x4
    mrs     x4, id_aa64pfr0_el1              // RAS (bits 28-31): the entries synchronise SErrors with ESB and read DISR_EL1
    ubfx    x4, x4, #28, #4
    adrp    x5, ras_present
    str     x4, [x5, :lo12:ras_present]

    // MAIR: attr0 = Device-nGnRnE, attr1 = Normal write-back read/write-allocate, attr2 = Normal non-cacheable
    ldr     x4, =0x44ff00
    msr     mair_el1, x4
    // TCR: 39-bit VA (T0SZ=25), 4 KiB granule, inner-shareable write-back, IPS from the CPU; AS (bit 36), 16-bit ASIDs, where the CPU has them
    mrs     x5, id_aa64mmfr0_el1
    ubfx    x6, x5, #4, #4                   // ASIDBits: 2 is 16 bits, 0 is 8
    cmp     x6, #2
    cset    x6, eq
    and     x5, x5, #0xf
    lsl     x5, x5, #32
    ldr     x4, =((25) | (1 << 8) | (1 << 10) | (3 << 12) | (1 << 23))   // EPD1 set: TTBR1 unused
    orr     x4, x4, x5
    orr     x4, x4, x6, lsl #36
    msr     tcr_el1, x4
    adrp    x4, l1_table
    add     x4, x4, :lo12:l1_table
    msr     ttbr0_el1, x4
    isb
    tlbi    vmalle1
    dsb     nsh
    isb
    // SCTLR: M, C, I; SA, SA0 (stack alignment); everything else off
    mrs     x4, sctlr_el1
    ldr     x5, =((1 << 0) | (1 << 2) | (1 << 12) | (1 << 3) | (1 << 4))
    orr     x4, x4, x5
    msr     sctlr_el1, x4
    isb

    mov     x0, x1                           // kernel_main(core index)
    bl      kernel_main
park:
    msr     daifset, #0xf
3:  wfe
    b       3b
.size _start, . - _start

// Blocks: [0, 1 GiB) device (the UART, the GIC, the watchdog, before the handoff is read); the kernel's RAM block (RAM_BASE's GiB), identity,
// normal; the user window's first GiB (VA 128 GiB, entry 128, as amd64's): EL0 read/write/execute (AP=01), never executed by the kernel
// (PXN), backed by USER_PA, for the start-up tests that run without a domain. A domain's table takes entries 0 to 127 only, so no program sees it.
// It is not global (nG): programs run at the same addresses, and a global translation a core still holds would answer for every ASID. QEMU's TCG
// drops its translations when the ASID changes, so only a real CPU shows it. The boot table's ASID is 0, which no domain gets.
// Everything else, RAM below the kernel's among it, is empty here and mapped from the range table (core/DirectMap.swift). QEMU's -kernel, which has
// no range table: all of its 3 GiB of RAM. AF, inner-shareable for normal.
.section .data.l1_table, "aw", %progbits
.globl l1_table
.balign 4096
l1_table:
    .quad   0x0000000000000000 | (1 << 0) | (0 << 2) | (1 << 10) | (2 << 8) | (1 << 53) | (1 << 54)
    .org    l1_table + 8 * (RAM_BASE >> 30)
    .quad   (RAM_BASE & ~0x3fffffff) | (1 << 0) | (1 << 2) | (1 << 10) | (3 << 8)
#ifndef BOARD
    .quad   0x0000000080000000 | (1 << 0) | (1 << 2) | (1 << 10) | (3 << 8) | (1 << 53) | (1 << 54)
    .quad   0x00000000C0000000 | (1 << 0) | (1 << 2) | (1 << 10) | (3 << 8)
#endif
    .org    l1_table + 8 * 128
    .quad   USER_PA | (1 << 0) | (1 << 2) | (1 << 6) | (1 << 10) | (1 << 11) | (3 << 8) | (1 << 53)
    .org    l1_table + 4096

.section .bss.boot_stacks, "aw", %nobits
.balign 16
boot_stacks:
    .skip   MAX_CORES * STACK_SIZE
boot_stacks_end:

// Exception vectors: any exception is a bug at this stage; report it and stop.
.macro vector n
.balign 0x80
    mov     x0, #\n
    b       exception_common
.endm
.section .text.vectors, "ax", %progbits
.balign 0x800
vectors:
    vector 0
    vector 1
    vector 2
    vector 3
    vector 4
    vector 5
    vector 6
    vector 7
.balign 0x80
    b       sync_lower                       // vector 8: synchronous exception from EL0 (AArch64)
.balign 0x80
    b       irq_lower                        // vector 9: interrupt from EL0 (the timer, and the other cores' kicks)
    vector 10
.balign 0x80
    b       serror_lower                     // vector 11: SError from EL0: a fault of the thread that ran
    vector 12
    vector 13
    vector 14
    vector 15
// A full frame (x0-x30, sp_el0, elr, spsr = 34 words, 16-byte aligned) as a real entry would save.
.macro LOWER_ENTRY name, handler
\name:
    sub     sp, sp, #288
    stp     x0, x1, [sp, #0]
    stp     x2, x3, [sp, #16]
    stp     x4, x5, [sp, #32]
    stp     x6, x7, [sp, #48]
    stp     x8, x9, [sp, #64]
    stp     x10, x11, [sp, #80]
    stp     x12, x13, [sp, #96]
    stp     x14, x15, [sp, #112]
    stp     x16, x17, [sp, #128]
    stp     x18, x19, [sp, #144]
    stp     x20, x21, [sp, #160]
    stp     x22, x23, [sp, #176]
    stp     x24, x25, [sp, #192]
    stp     x26, x27, [sp, #208]
    stp     x28, x29, [sp, #224]
    mrs     x3, cntvct_el0                   // entry time, kept in the frame's spare word (34)
    str     x3, [sp, #272]
    mrs     x0, sp_el0
    mrs     x1, elr_el1
    mrs     x2, spsr_el1
    stp     x30, x0, [sp, #240]
    stp     x1, x2, [sp, #256]
    mov     x0, sp
    mrs     x1, esr_el1
    // An SError the thread's accesses raised and that is still pending is synchronised here (ESB, with RAS: deferred into DISR_EL1, the A
    // flag masked since entry), so it is charged to this thread and not taken at the next return to EL0, in whatever thread that is.
    mov     x2, #0
    adrp    x3, ras_present
    ldr     x3, [x3, :lo12:ras_present]
    cbz     x3, 1f
    hint    #16                              // esb
    mrs     x2, S3_0_C12_C1_1                // DISR_EL1
    msr     S3_0_C12_C1_1, xzr
1:
    bl      \handler
    ldp     x30, x0, [sp, #240]
    ldp     x1, x2, [sp, #256]
    msr     sp_el0, x0
    msr     elr_el1, x1
    msr     spsr_el1, x2
    ldp     x0, x1, [sp, #0]
    ldp     x2, x3, [sp, #16]
    ldp     x4, x5, [sp, #32]
    ldp     x6, x7, [sp, #48]
    ldp     x8, x9, [sp, #64]
    ldp     x10, x11, [sp, #80]
    ldp     x12, x13, [sp, #96]
    ldp     x14, x15, [sp, #112]
    ldp     x16, x17, [sp, #128]
    ldp     x18, x19, [sp, #144]
    ldp     x20, x21, [sp, #160]
    ldp     x22, x23, [sp, #176]
    ldp     x24, x25, [sp, #192]
    ldp     x26, x27, [sp, #208]
    ldp     x28, x29, [sp, #224]
    add     sp, sp, #288
    eret
.endm
LOWER_ENTRY sync_lower, kernel_sync_lower
LOWER_ENTRY irq_lower, kernel_irq_lower
LOWER_ENTRY serror_lower, kernel_serror_lower
// void arch_resume(frame): continue the thread whose saved frame this is, on a fresh kernel stack
// (the kernel keeps no per-thread stack: a frame is the whole saved state). Does not return.
.globl arch_resume
arch_resume:
    mov     x30, x0
    mrs     x1, tpidr_el1
    adrp    x2, boot_stacks_end
    add     x2, x2, :lo12:boot_stacks_end
    mov     x3, #STACK_SIZE
    msub    x2, x1, x3, x2
    mov     sp, x2
    // the stored frame keeps sp, elr, spsr in words 8-10 and x8-x10 in 31-33 (Sched.swift `slot`: the short frame is two lines)
    ldr     x1, [x30, #64]
    ldp     x2, x3, [x30, #72]
    msr     sp_el0, x1
    msr     elr_el1, x2
    msr     spsr_el1, x3
    ldp     x0, x1, [x30, #0]
    ldp     x2, x3, [x30, #16]
    ldp     x4, x5, [x30, #32]
    ldp     x6, x7, [x30, #48]
    ldp     x8, x9, [x30, #248]
    ldr     x10, [x30, #264]
    ldr     x11, [x30, #88]
    ldp     x12, x13, [x30, #96]
    ldp     x14, x15, [x30, #112]
    ldp     x16, x17, [x30, #128]
    ldp     x18, x19, [x30, #144]
    ldp     x20, x21, [x30, #160]
    ldp     x22, x23, [x30, #176]
    ldp     x24, x25, [x30, #192]
    ldp     x26, x27, [x30, #208]
    ldp     x28, x29, [x30, #224]
    ldr     x30, [x30, #240]
    eret
// An exception in the kernel. The report must not depend on what broke, and must not repeat silently when it breaks too: it runs on the
// boot address space (the active root may be what is gone), and an exception taken during it goes, once, to a second report on this
// core's whole stack, which says what the first one was about. A third stops the core.
exception_common:
    mrs     x1, esr_el1
    mrs     x2, elr_el1
    mrs     x3, far_el1
    adrp    x9, l1_table
    add     x9, x9, :lo12:l1_table
    msr     ttbr0_el1, x9
    isb
    mrs     x9, tpidr_el1
    adrp    x10, exception_first
    add     x10, x10, :lo12:exception_first
    add     x10, x10, x9, lsl #5             // this core's: exceptions so far, and the first one's esr, elr, far
    ldr     x11, [x10]
    add     x12, x11, #1
    str     x12, [x10]
    cbnz    x11, 1f
    stp     x1, x2, [x10, #8]
    str     x3, [x10, #24]
    mov     x4, x30                          // the faulting code's link register and frame pointer: a fault in a
    mov     x5, x29                          // shared outlined helper is named by its caller (lr) and the chain (fp)
    bl      kernel_exception                 // does not return
    b       park
1:  cmp     x11, #1
    b.ne    park
    adrp    x11, boot_stacks_end
    add     x11, x11, :lo12:boot_stacks_end
    mov     x12, #STACK_SIZE
    msub    x11, x9, x12, x11
    mov     sp, x11
    mov     x29, xzr
    ldp     x4, x5, [x10, #8]
    ldr     x6, [x10, #24]
    bl      kernel_exception_again           // does not return
    b       park
// void arch_panic_without_stack(void): the panic test's fault with sp pointing nowhere (HandoffReport.swift).
.globl arch_panic_without_stack
arch_panic_without_stack:
    mov     x0, #0x700000000000
    mov     sp, x0
    str     xzr, [sp]
    b       park
.section .bss.exception_first, "aw", %nobits
.balign 32
exception_first:
    .skip   MAX_CORES * 32

// Nonzero when the CPU has RAS (ID_AA64PFR0_EL1.RAS): the EL0 entries run ESB and read DISR_EL1 (vectors, LOWER_ENTRY).
.section .data.ras_present, "aw", %progbits
.balign 8
.globl ras_present
ras_present:
    .quad   0
