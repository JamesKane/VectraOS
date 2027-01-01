// SPDX-License-Identifier: BSD-2-Clause
// Entry from the boot stage (platform §3.3): MMU and caches off, at EL1 or EL2,
// identity-addressed, x0 = BootInfo. Nothing here uses an address that needs a
// relocation before the jump to the high map.

#include "cpu.h"

// SCTLR_EL1 with the MMU off: only the RES1 bits. Every core starts from it,
// whatever firmware left, so none gives EL0 more than another (UCT, UCI and DZE
// are all clear).
.macro sctlr_off reg
    mov \reg, #0x0800
    movk \reg, #0x30d0, lsl #16
.endm

// From EL2, if that is where we are, to EL1 (kernel §6.2). Uses x0. Everything
// EL2 holds that could trap or alter EL1 is set, not left as firmware had it.
.macro drop_to_el1
    mrs x0, currentel
    cmp x0, #8
    b.ne 9f

    // Drop from EL2 to EL1 (kernel §6.2).
    mov x0, #(1 << 31)              // EL1 is AArch64
    orr x0, x0, #(1 << 40)          // do not trap pointer authentication keys
    orr x0, x0, #(1 << 41)          // or its instructions
    msr hcr_el2, x0
    // Firmware runs with E2H set (VHE), under which CPTR_EL2, CNTHCTL_EL2 and
    // the names of SCTLR_EL1 mean other things: clear it before they are written.
    isb
    mov x0, #3                      // EL1 has the physical counter and timer
    msr cnthctl_el2, x0
    msr cntvoff_el2, xzr
    mov x0, #0x33ff
    msr cptr_el2, x0
    mrs x0, S3_4_C12_C9_5           // ICC_SRE_EL2
    orr x0, x0, #0xf
    msr S3_4_C12_C9_5, x0
    isb
    msr S3_4_C12_C11_0, xzr         // ICH_HCR_EL2: no trap of the CPU interface
    msr hstr_el2, xzr
    // The id under which a broadcast TLB invalidate matches, on every core.
    msr vttbr_el2, xzr
    // MDCR_EL2: no debug or PMU traps, and every event counter EL1's.
    mrs x0, id_aa64dfr0_el1
    ubfx x0, x0, #8, #4             // PMUVer
    cbz x0, 1f
    cmp x0, #0xf                    // not the architecture's
    b.eq 1f
    mrs x0, pmcr_el0
    ubfx x0, x0, #11, #5            // PMCR_EL0.N, as HPMN
    b 2f
1:  mov x0, #0
2:  msr mdcr_el2, x0
    // HCRX_EL2, where there is one (FEAT_HCX).
    mrs x0, id_aa64mmfr1_el1
    ubfx x0, x0, #40, #4
    cbz x0, 3f
    msr S3_4_C1_C2_2, xzr
    // The fine-grained traps (FEAT_FGT), and the activity monitors' with them.
3:  mrs x0, id_aa64mmfr0_el1
    ubfx x0, x0, #56, #4
    cbz x0, 4f
    msr S3_4_C1_C1_4, xzr           // HFGRTR_EL2
    msr S3_4_C1_C1_5, xzr           // HFGWTR_EL2
    msr S3_4_C1_C1_6, xzr           // HFGITR_EL2
    msr S3_4_C3_C1_4, xzr           // HDFGRTR_EL2
    msr S3_4_C3_C1_5, xzr           // HDFGWTR_EL2
    mrs x0, id_aa64pfr0_el1
    ubfx x0, x0, #44, #4            // AMU
    cbz x0, 4f
    msr S3_4_C3_C1_6, xzr           // HAFGRTR_EL2
    // MPAM (MPAM or MPAM_frac): the default partition, and no traps.
4:  mrs x0, id_aa64pfr0_el1
    ubfx x0, x0, #40, #4
    cbnz x0, 5f
    mrs x0, id_aa64pfr1_el1
    ubfx x0, x0, #16, #4
    cbz x0, 6f
5:  msr S3_4_C10_C5_0, xzr          // MPAM2_EL2
    mrs x0, S3_0_C10_C4_4           // MPAMIDR_EL1
    tbz x0, #17, 6f                 // HAS_HCR
    msr S3_4_C10_C4_0, xzr          // MPAMHCR_EL2
6:  mrs x0, midr_el1
    msr vpidr_el2, x0
    mrs x0, mpidr_el1
    msr vmpidr_el2, x0
    sctlr_off x0
    msr sctlr_el1, x0
    mov x0, #0x3c5
    msr spsr_el2, x0
    adr x0, 9f
    msr elr_el2, x0
    eret

9:
.endm

    .section .text.entry, "ax"
    .global _start
_start:
    msr daifset, #0xf
    mov x19, x0
    drop_to_el1

    sctlr_off x0                    // also where the entry was at EL1
    msr sctlr_el1, x0
    msr cpacr_el1, xzr              // no FP or vector until the kernel enables it
    isb
    msr spsel, #1
    adrp x0, boot_stack_top
    add x0, x0, :lo12:boot_stack_top
    mov sp, x0

    mov x0, x19
    bl early_tables                 // returns TTBR0 in x0, TTBR1 in x1

    msr ttbr0_el1, x0
    msr ttbr1_el1, x1
    bl early_mmu_registers
    tlbi vmalle1
    dsb nsh
    isb
    mrs x0, sctlr_el1
    orr x0, x0, #(1 << 0)           // M
    orr x0, x0, #(1 << 2)           // C
    orr x0, x0, #(1 << 12)          // I
    bic x0, x0, #(1 << 1)           // A
    msr sctlr_el1, x0
    isb

    // high = physical - region + KERNEL_BASE; BootInfo is at region + 64 KiB.
    sub x20, x19, #0x10000
    movz x21, #0xffff, lsl #48
    movk x21, #0xffc0, lsl #32
    adr x0, 3f
    sub x0, x0, x20
    add x0, x0, x21
    br x0

3:  adrp x0, boot_stack_top
    add x0, x0, :lo12:boot_stack_top
    mov sp, x0
    adrp x0, vectors
    add x0, x0, :lo12:vectors
    msr vbar_el1, x0
    isb
    add x0, x21, #0x10000
    mov x29, #0
    bl kernel_main
4:  wfi
    b 4b

// kernel_tables_switch(x0 = root, x1 = an empty table, x2 = physical - virtual)
// Runs at its identity address, so that the high half can be taken away whole
// before the new tables replace it: blocks and pages never both translate one
// address.
    .text
    .global kernel_tables_switch
kernel_tables_switch:
    adr x3, 1f
    add x3, x3, x2
    br x3
1:  msr ttbr1_el1, x1
    isb
    tlbi vmalle1
    dsb nsh
    isb
    msr ttbr1_el1, x0
    isb
    adr x3, 2f
    sub x3, x3, x2
    br x3
2:  msr ttbr0_el1, x1               // nothing below
    isb
    tlbi vmalle1
    dsb nsh
    isb
    ret

// There is one panic stack: the first core to need it has it, again if it faults
// while panicking, and any other stops here. MPIDR's bit 31 reads as one, so it
// is never the zero of an unowned stack.
fatal_entry:
    mrs x1, mpidr_el1
    adrp x2, panic_owner
    add x2, x2, :lo12:panic_owner
1:  ldaxr x3, [x2]
    cbz x3, 2f
    cmp x3, x1
    b.eq 3f
    clrex
    wfe
    b 1b
2:  stxr w4, x1, [x2]
    cbnz w4, 1b
3:  adrp x1, panic_stack_top
    add x1, x1, :lo12:panic_stack_top
    mov sp, x1
    mrs x1, esr_el1
    mrs x2, elr_el1
    mrs x3, far_el1
    b kernel_exception

.macro fatal n
    .balign 0x80
    msr spsel, #1
    mov x0, #\n
    b fatal_entry
.endm

// An entry from user mode: every register into the current thread's frame.
.macro from_user handler
    .balign 0x80
    stp x0, x1, [sp, #-16]!
    mrs x0, tpidr_el1
    ldr x0, [x0, #CPU_REGS]
    b \handler
.endm

    .text
    .balign 0x800
vectors:
    fatal 0
    fatal 1
    fatal 2
    fatal 3
    fatal 4                         // synchronous in the kernel
    fatal 5                         // interrupts stay masked in the kernel
    fatal 6
    fatal 7
    from_user user_sync
    from_user user_irq
    fatal 10
    fatal 11                        // SError
    fatal 12
    fatal 13
    fatal 14
    fatal 15

.macro save_user
    stp x2, x3, [x0, #16]
    stp x4, x5, [x0, #32]
    stp x6, x7, [x0, #48]
    stp x8, x9, [x0, #64]
    stp x10, x11, [x0, #80]
    stp x12, x13, [x0, #96]
    stp x14, x15, [x0, #112]
    stp x16, x17, [x0, #128]
    stp x18, x19, [x0, #144]
    stp x20, x21, [x0, #160]
    stp x22, x23, [x0, #176]
    stp x24, x25, [x0, #192]
    stp x26, x27, [x0, #208]
    stp x28, x29, [x0, #224]
    ldp x2, x3, [sp], #16
    stp x2, x3, [x0, #0]
    mrs x2, sp_el0
    stp x30, x2, [x0, #240]
    mrs x2, elr_el1
    mrs x3, spsr_el1
    stp x2, x3, [x0, #256]
    mov x29, #0
.endm

user_sync:
    save_user
    mrs x0, esr_el1
    mrs x1, far_el1
    bl trap_user_sync
user_irq:
    save_user
    bl trap_user_irq

// machine_return(const struct user_regs *, stack top): into user mode. The
// kernel's stack is emptied for the next entry.
    .global machine_return
machine_return:
    mov sp, x1
    ldp x2, x3, [x0, #256]
    msr elr_el1, x2
    msr spsr_el1, x3
    ldp x30, x2, [x0, #240]
    msr sp_el0, x2
    ldp x2, x3, [x0, #16]
    ldp x4, x5, [x0, #32]
    ldp x6, x7, [x0, #48]
    ldp x8, x9, [x0, #64]
    ldp x10, x11, [x0, #80]
    ldp x12, x13, [x0, #96]
    ldp x14, x15, [x0, #112]
    ldp x16, x17, [x0, #128]
    ldp x18, x19, [x0, #144]
    ldp x20, x21, [x0, #160]
    ldp x22, x23, [x0, #176]
    ldp x24, x25, [x0, #192]
    ldp x26, x27, [x0, #208]
    ldp x28, x29, [x0, #224]
    ldp x0, x1, [x0, #0]
    eret

// machine_start_running(stack): onto the stack and into the loop.
    .global machine_start_running
machine_start_running:
    mov sp, x0
    mov x29, #0
    b kernel_run

// fp_save(area), fp_load(area): q0-q31, then FPSR and FPCR.
    .arch_extension fp
    .arch_extension simd
.macro fp_pairs op
    \op q0, q1, [x0, #0]
    \op q2, q3, [x0, #32]
    \op q4, q5, [x0, #64]
    \op q6, q7, [x0, #96]
    \op q8, q9, [x0, #128]
    \op q10, q11, [x0, #160]
    \op q12, q13, [x0, #192]
    \op q14, q15, [x0, #224]
    \op q16, q17, [x0, #256]
    \op q18, q19, [x0, #288]
    \op q20, q21, [x0, #320]
    \op q22, q23, [x0, #352]
    \op q24, q25, [x0, #384]
    \op q26, q27, [x0, #416]
    \op q28, q29, [x0, #448]
    \op q30, q31, [x0, #480]
.endm
    .global fp_save
fp_save:
    fp_pairs stp
    mrs x1, fpsr
    mrs x2, fpcr
    str x1, [x0, #512]
    str x2, [x0, #520]
    ret
    .global fp_load
fp_load:
    fp_pairs ldp
    ldr x1, [x0, #512]
    ldr x2, [x0, #520]
    msr fpsr, x1
    msr fpcr, x2
    ret

// A started core (PSCI CPU_ON): MMU off, x0 = the address of its parameters:
// ttbr0, ttbr1, mair, tcr, stack, index, physical - virtual.
    .global secondary_entry
secondary_entry:
    msr daifset, #0xf
    mov x20, x0
    drop_to_el1
    ldp x1, x2, [x20, #0]
    ldp x3, x4, [x20, #16]
    ldp x21, x22, [x20, #32]        // stack, index
    ldr x23, [x20, #48]             // physical - virtual
    msr ttbr0_el1, x1
    msr ttbr1_el1, x2
    msr mair_el1, x3
    msr tcr_el1, x4
    msr cpacr_el1, xzr
    isb
    tlbi vmalle1
    dsb nsh
    isb
    sctlr_off x0
    orr x0, x0, #(1 << 0)           // M
    orr x0, x0, #(1 << 2)           // C
    orr x0, x0, #(1 << 12)          // I
    msr sctlr_el1, x0
    isb
    // TTBR0 holds the early identity map: jump to the link address.
    adr x0, 1f
    sub x0, x0, x23
    br x0
1:  msr spsel, #1
    mov sp, x21
    adrp x0, vectors
    add x0, x0, :lo12:vectors
    msr vbar_el1, x0
    isb
    mov x0, x22
    mov x29, #0
    bl secondary_start
2:  wfi
    b 2b

// machine_warm_enter(x0 from, x1 length, x2 region, x3 entry, x4 info, x5 the
// code's frame, x6 the identity root): onto the identity map, then the copied
// code below. Called on the boot core with every interrupt masked; no stack is
// used from here.
    .text
    .global machine_warm_enter
machine_warm_enter:
    msr daifset, #0xf
    msr ttbr0_el1, x6
    isb
    tlbi vmalle1
    dsb nsh
    isb
    br x5

// Copied to a frame outside the kernel region, which it overwrites: position
// independent, and reached at its physical address. The copy is made with the
// caches on, and cleaned to memory before they go off, for the new kernel
// starts with the MMU off (kernel §6.2).
    .section .rodata
    .balign 16
    .global warm_code_start
    .global warm_code_end
warm_code_start:
    mov x9, x2                      // to
    add x10, x2, x1                 // the image's end
1:  ldp x11, x12, [x0], #16
    stp x11, x12, [x9], #16
    cmp x9, x10
    b.lo 1b
    add x10, x2, #0x7f0, lsl #12    // the panic record, which is kept
2:  cmp x9, x10
    b.hs 3f
    stp xzr, xzr, [x9], #16
    b 2b
3:  dsb sy
    // Caches off first: while C is set the core may bring a line of the region
    // back at any time after it was invalidated.
    mrs x11, sctlr_el1
    bic x11, x11, #(1 << 0)         // M
    bic x11, x11, #(1 << 2)         // C
    bic x11, x11, #(1 << 12)        // I
    msr sctlr_el1, x11
    isb
    mrs x11, ctr_el0
    ubfx x11, x11, #16, #4
    mov x12, #4
    lsl x12, x12, x11               // the data line's size
    add x10, x2, #0x800, lsl #12    // the whole region
    mov x9, x2
4:  dc civac, x9
    add x9, x9, x12
    cmp x9, x10
    b.lo 4b
    dsb sy
    tlbi vmalle1
    dsb nsh
    ic iallu
    dsb nsh
    isb
    mov x0, x4
    br x3
warm_code_end:

    .bss
    .balign 16
    .space 16384
boot_stack_top:
    .space 4096
panic_stack_top:
    .balign 8
    .global panic_owner
panic_owner:
    .space 8
