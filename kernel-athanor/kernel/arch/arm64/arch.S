// What Swift cannot say. Declared in kernel/include/arch.h.
.text
#include "handoff.h"
.globl arch_core_index
arch_core_index:
    mrs     x0, tpidr_el1                    // set by _start: the dense index
    ret
.globl arch_midr
arch_midr:
    mrs     x0, midr_el1
    ret
.globl arch_mpidr
arch_mpidr:
    mrs     x0, mpidr_el1
    ret
.globl arch_cntfrq
arch_cntfrq:
    mrs     x0, cntfrq_el0
    ret
.globl arch_cntvct
arch_cntvct:
    isb
    mrs     x0, cntvct_el0
    ret
.globl arch_current_el
arch_current_el:
    mrs     x0, CurrentEL
    lsr     x0, x0, #2
    ret
.globl arch_mmio_write32
arch_mmio_write32:
    str     w1, [x0]
    ret
.globl arch_mmio_read32
arch_mmio_read32:
    ldr     w0, [x0]
    ret
.globl arch_mmio_write64
arch_mmio_write64:                           // one 64-bit access (the GIC ITS's and redistributor's 64-bit registers)
    str     x1, [x0]
    ret
.globl arch_mmio_read64
arch_mmio_read64:
    ldr     x0, [x0]
    ret
.globl arch_dc_cvac
arch_dc_cvac:                                // x0 = address, x1 = length: clean to the point of coherency
    add     x1, x0, x1
    bic     x0, x0, #63
1:  dc      cvac, x0
    add     x0, x0, #64
    cmp     x0, x1
    b.lo    1b
    dsb     sy
    ret
.globl arch_dc_ivac
arch_dc_ivac:                                // x0 = address, x1 = length: invalidate (callers clean first: no line is dirty)
    add     x1, x0, x1
    bic     x0, x0, #63
1:  dc      ivac, x0
    add     x0, x0, #64
    cmp     x0, x1
    b.lo    1b
    dsb     sy
    ret
.globl arch_dsb_sy
arch_dsb_sy:
    dsb     sy
    ret
.globl arch_wfe
arch_wfe:
    wfe
    ret
.globl arch_sev
arch_sev:
    dsb     ish
    sev
    ret
.globl arch_halt
arch_halt:
    msr     daifset, #0xf
1:  wfe
    b       1b
.globl arch_entry_address
arch_entry_address:
    adrp    x0, _start
    add     x0, x0, :lo12:_start
    ret
// PSCI: the conduit is the firmware's (the FADT's flag, in the handoff): QEMU virt without EL2 takes hvc, the board smc.
.macro psci
    ldr     x9, =HANDOFF
    ldr     x10, [x9]
    ldr     x11, =HANDOFF_MAGIC
    cmp     x10, x11
    b.ne    1f
    ldr     x10, [x9, #16]
    cbnz    x10, 2f
1:  hvc     #0
    b       3f
2:  smc     #0
3:
.endm
// int64_t arch_psci_cpu_on(mpidr, entry, context)
.globl arch_psci_cpu_on
arch_psci_cpu_on:
    mov     x3, x2
    mov     x2, x1
    mov     x1, x0
    ldr     x0, =0xC4000003                  // CPU_ON (SMC64 calling convention)
    psci
    ret
// int64_t arch_psci_call(fn, a1, a2): a PSCI function by its id (the registers are already where PSCI wants them); its result.
.globl arch_psci_call
arch_psci_call:
    psci
    ret
// Where a run ends. QEMU: SYSTEM_OFF (the process exits). The board: SYSTEM_RESET, never OFF (off would need the owner's
// finger); its watchdog is the backstop for a reset that does not come.
.globl arch_psci_system_off
arch_psci_system_off:
#ifdef BOARD
    ldr     x0, =0x84000009                  // SYSTEM_RESET
#else
    ldr     x0, =0x84000008                  // SYSTEM_OFF
#endif
    psci
    b       arch_halt

.globl arch_user_blob_start
arch_user_blob_start:
    adrp    x0, user_blob_start
    add     x0, x0, :lo12:user_blob_start
    ret
.globl arch_user_blob_end
arch_user_blob_end:
    adrp    x0, user_blob_end
    add     x0, x0, :lo12:user_blob_end
    ret
.globl arch_sync_icache
arch_sync_icache:
    add     x1, x0, x1
    bic     x0, x0, #63
1:  dc      cvau, x0
    add     x0, x0, #64
    cmp     x0, x1
    b.lo    1b
    dsb     ish
    ic      ialluis
    dsb     ish
    isb
    ret
// The steps of the same apart, for Crucible.cleanCode and syncCode: each names a line every `step` bytes of [from, to).
// uint64_t arch_ctr(void): CTR_EL0. void arch_code_barrier(void): stores and cache maintenance before it are done, and what this core fetched is
// fetched again. void arch_clean_code(from, to, step): no barrier. void arch_invalidate_code(from, to, step) and
// void arch_invalidate_code_all(void): on every core, and done there on return.
.globl arch_ctr
arch_ctr:
    mrs     x0, ctr_el0
    ret
.globl arch_code_barrier
arch_code_barrier:
    dsb     ish
    isb
    ret
.globl arch_clean_code
arch_clean_code:
1:  dc      cvau, x0
    add     x0, x0, x2
    cmp     x0, x1
    b.lo    1b
    ret
.globl arch_invalidate_code
arch_invalidate_code:
1:  ic      ivau, x0
    add     x0, x0, x2
    cmp     x0, x1
    b.lo    1b
    dsb     ish
    ret
.globl arch_invalidate_code_all
arch_invalidate_code_all:
    ic      ialluis
    dsb     ish
    ret
.globl arch_enter_user
arch_enter_user:
    mov     x2, #2                           // CNTKCTL_EL1.EL0VCTEN: EL0 may read the counter
    msr     cntkctl_el1, x2
    msr     elr_el1, x0
    msr     sp_el0, x1
    mov     x2, #0x80
    msr     spsr_el1, x2                     // EL0t, IRQs masked (see el0Spsr in Sched.swift)
    isb
    eret

// void arch_set_ttbr0(value): the domain's table and ASID. No TLB flush: ASIDs tell the entries apart.
.globl arch_set_ttbr0
arch_set_ttbr0:
    msr     ttbr0_el1, x0
    isb
    ret
.globl arch_tlb_flush_all
arch_tlb_flush_all:
    dsb     ishst
    tlbi    vmalle1
    dsb     ish
    isb
    ret
.globl arch_cntvct_fast
arch_cntvct_fast:
    mrs     x0, cntvct_el0                   // no isb: for the kernel's own timing of itself
    ret

// ---- milestone 5: frames and faults ----
.globl arch_zero_page
arch_zero_page:                              // x0 = physical address of a 4 KiB page
    add     x1, x0, #4096
1:  stp     xzr, xzr, [x0], #16
    stp     xzr, xzr, [x0], #16
    stp     xzr, xzr, [x0], #16
    stp     xzr, xzr, [x0], #16
    cmp     x0, x1
    b.lo    1b
    ret
.globl arch_copy_page
arch_copy_page:                              // x0 = to, x1 = from
    add     x2, x0, #4096
1:  ldp     x3, x4, [x1], #16
    stp     x3, x4, [x0], #16
    ldp     x3, x4, [x1], #16
    stp     x3, x4, [x0], #16
    cmp     x0, x2
    b.lo    1b
    ret
.globl arch_far
arch_far:
    mrs     x0, far_el1
    ret
.globl arch_dsb_ishst
arch_dsb_ishst:
    dsb     ishst
    ret
.globl arch_wide_asids
arch_wide_asids:                             // 1 when this core's ASIDs are 16 bits wide (TCR_EL1.AS, start.S)
    mrs     x0, tcr_el1
    ubfx    x0, x0, #36, #1
    ret
.globl arch_tlb_flush_asid
arch_tlb_flush_asid:                         // x0 = asid: everything of one address space, cached walks too, on every core; done when it returns
    lsl     x0, x0, #48
    dsb     ishst
    tlbi    aside1is, x0
    dsb     ish
    isb
    ret

// ---- milestone 7: the GICv3 CPU interface (system registers) and SGIs ----
.globl arch_wfi
arch_wfi:
    dsb     sy                               // what this core wrote has completed before it sleeps
    wfi                                      // wakes on a pending interrupt even with PSTATE.I set
    ret
// void arch_gic_cpu_enable(void): this core takes group-1 interrupts at every priority into ICC_IAR1 (none are delivered as exceptions: PSTATE.I stays set)
.globl arch_gic_cpu_enable
arch_gic_cpu_enable:
    mrs     x0, S3_0_C12_C12_5               // ICC_SRE_EL1
    orr     x0, x0, #1
    msr     S3_0_C12_C12_5, x0
    isb
    mov     x0, #0xff
    msr     S3_0_C4_C6_0, x0                 // ICC_PMR_EL1
    msr     S3_0_C12_C12_3, xzr              // ICC_BPR1_EL1
    mov     x0, #1
    msr     S3_0_C12_C12_7, x0               // ICC_IGRPEN1_EL1
    isb
    ret
// uint64_t arch_gic_ack(void): the interrupt id (1023: none), and end of interrupt for a real one
.globl arch_gic_ack
arch_gic_ack:
    mrs     x0, S3_0_C12_C12_0               // ICC_IAR1_EL1
    dsb     sy                               // the GIC has seen the acknowledge before anything after it: a kick sent from here on is a new one, not merged with this
    and     x1, x0, #0xffffff
    sub     x2, x1, #1020
    cmp     x2, #4
    b.lo    1f                               // 1020 to 1023: special ids, nothing to end (LPIs, 8192 and up, are ended)
    msr     S3_0_C12_C12_1, x1               // ICC_EOIR1_EL1
    isb
1:  mov     x0, x1
    ret
// void arch_sgi(mpidr): SGI 0 to the core with that (masked) MPIDR; Aff0 must be below 16
.globl arch_sgi
arch_sgi:
    and     x1, x0, #0xf
    mov     x2, #1
    lsl     x2, x2, x1
    ubfx    x3, x0, #8, #8
    orr     x2, x2, x3, lsl #16
    ubfx    x3, x0, #16, #8
    orr     x2, x2, x3, lsl #32
    ubfx    x3, x0, #32, #8
    orr     x2, x2, x3, lsl #48
    dsb     ishst
    msr     S3_0_C12_C11_5, x2               // ICC_SGI1R_EL1
    isb
    ret

// ---- slice 2: the direct map ----
// The boot page table and a pool of table pages for the direct map's 2 MiB leaves (zeroed with .bss; the Swift side
// counts what it has used). Assembly because Swift cannot place a page-aligned static.
.globl arch_l1_table
arch_l1_table:
    adrp    x0, l1_table
    add     x0, x0, :lo12:l1_table
    ret
.globl arch_dmap_pool
arch_dmap_pool:
    adrp    x0, dmap_pool
    add     x0, x0, :lo12:dmap_pool
    ret
.section .bss.dmap_pool, "aw", %nobits
.balign 4096
dmap_pool:
    .space  4096 * 64
.text

// ---- slice 3b: calls from EL0 ----
// void arch_run_user(entry, user_sp): enters EL0 and RETURNS (to this call's caller) when the program ends in arch_leave_user.
// The callee-saved registers and the stack pointer wait in user_save: one boot-core test runs at a time.
.globl arch_run_user
arch_run_user:
    adrp    x2, user_save
    add     x2, x2, :lo12:user_save
    mrs     x4, tpidr_el1                    // this core's index: one save area each (128 bytes)
    add     x2, x2, x4, lsl #7
    stp     x19, x20, [x2, #0]
    stp     x21, x22, [x2, #16]
    stp     x23, x24, [x2, #32]
    stp     x25, x26, [x2, #48]
    stp     x27, x28, [x2, #64]
    stp     x29, x30, [x2, #80]
    mov     x3, sp
    str     x3, [x2, #96]
    mov     x2, #2                           // CNTKCTL_EL1.EL0VCTEN
    msr     cntkctl_el1, x2
    msr     elr_el1, x0
    msr     sp_el0, x1
    mov     x2, #0x80
    msr     spsr_el1, x2                     // EL0t, IRQs masked
    isb
    eret
.globl arch_leave_user
arch_leave_user:                              // from the exception's kernel stack: back to arch_run_user's caller
    adrp    x2, user_save
    add     x2, x2, :lo12:user_save
    mrs     x4, tpidr_el1                    // this core's index: one save area each (128 bytes)
    add     x2, x2, x4, lsl #7
    ldp     x19, x20, [x2, #0]
    ldp     x21, x22, [x2, #16]
    ldp     x23, x24, [x2, #32]
    ldp     x25, x26, [x2, #48]
    ldp     x27, x28, [x2, #64]
    ldp     x29, x30, [x2, #80]
    ldr     x3, [x2, #96]
    mov     sp, x3
    ret
.globl arch_abi_blob_start
arch_abi_blob_start:
    adrp    x0, abi_blob_start
    add     x0, x0, :lo12:abi_blob_start
    ret
.globl arch_abi_blob_end
arch_abi_blob_end:
    adrp    x0, abi_blob_end
    add     x0, x0, :lo12:abi_blob_end
    ret
.section .bss.user_save, "aw", %nobits
.balign 16
user_save:
    .space  128 * 16                 // MAX_CORES
.text
.globl arch_tlbi_va
arch_tlbi_va:                                 // x0 = VA[55:12] | ASID << 48: one page of one address space, on every core
    dsb     ishst
    tlbi    vae1is, x0
    dsb     ish
    isb
    ret
.globl arch_vm_blob_start
arch_vm_blob_start:
    adrp    x0, vm_blob_start
    add     x0, x0, :lo12:vm_blob_start
    ret
.globl arch_vm_blob_end
arch_vm_blob_end:
    adrp    x0, vm_blob_end
    add     x0, x0, :lo12:vm_blob_end
    ret

// void arch_run_frame(frame): enters EL0 on a saved frame (x0-x30, sp, elr, spsr: 34 words) and RETURNS to this call's caller when the
// threads are done (arch_leave_user). Same bookkeeping as arch_run_user.
.globl arch_run_frame
arch_run_frame:
    adrp    x2, user_save
    add     x2, x2, :lo12:user_save
    mrs     x4, tpidr_el1                    // this core's index: one save area each (128 bytes)
    add     x2, x2, x4, lsl #7
    stp     x19, x20, [x2, #0]
    stp     x21, x22, [x2, #16]
    stp     x23, x24, [x2, #32]
    stp     x25, x26, [x2, #48]
    stp     x27, x28, [x2, #64]
    stp     x29, x30, [x2, #80]
    mov     x3, sp
    str     x3, [x2, #96]
    mov     x2, #2                           // CNTKCTL_EL1.EL0VCTEN
    msr     cntkctl_el1, x2
    mov     x30, x0
    ldr     x1, [x30, #248]
    msr     sp_el0, x1
    ldp     x2, x3, [x30, #256]
    msr     elr_el1, x2
    msr     spsr_el1, x3
    ldp     x0, x1, [x30, #0]
    ldp     x2, x3, [x30, #16]
    ldp     x4, x5, [x30, #32]
    ldp     x6, x7, [x30, #48]
    ldp     x8, x9, [x30, #64]
    ldp     x10, x11, [x30, #80]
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
    isb
    eret

// void arch_timer_arm(count): the virtual timer fires once, when the counter reaches `count` (at once if it has: a one-shot per core).
// arch_timer_stop cancels it. The count itself, not CNTV_TVAL: that one is 32 bits signed, and a timer 2^31 ticks away or more (2.1 s of a
// 1 GHz counter) would be past already and fire over and over.
.globl arch_timer_arm
arch_timer_arm:
    msr     cntv_cval_el0, x0
    mov     x1, #1
    msr     cntv_ctl_el0, x1                 // enabled, unmasked
    isb
    ret
.globl arch_timer_stop
arch_timer_stop:
    msr     cntv_ctl_el0, xzr
    isb
    ret
.globl arch_thr_blob_start
arch_thr_blob_start:
    adrp    x0, thr_blob_start
    add     x0, x0, :lo12:thr_blob_start
    ret
.globl arch_thr_blob_end
arch_thr_blob_end:
    adrp    x0, thr_blob_end
    add     x0, x0, :lo12:thr_blob_end
    ret

.globl arch_timer_enabled
arch_timer_enabled:                          // 1 while this core's virtual timer is armed
    mrs     x0, cntv_ctl_el0
    and     x0, x0, #1
    ret
.globl arch_timer_due
arch_timer_due:                              // 1 while this core's virtual timer is armed and its time has come (ISTATUS)
    isb
    mrs     x0, cntv_ctl_el0
    ubfx    x0, x0, #2, #1
    ret
.globl arch_mc_blob_start
arch_mc_blob_start:
    adrp    x0, mc_blob_start
    add     x0, x0, :lo12:mc_blob_start
    ret
.globl arch_mc_blob_end
arch_mc_blob_end:
    adrp    x0, mc_blob_end
    add     x0, x0, :lo12:mc_blob_end
    ret

// EL0 may read the counter (CNTKCTL_EL1.EL0VCTEN and EL0PCTEN): a user program reads time without a call.
.globl arch_el0_counter
arch_el0_counter:
    mrs     x0, cntkctl_el1
    orr     x0, x0, #3
    msr     cntkctl_el1, x0
    ret

.globl arch_set_tpidr_el0
arch_set_tpidr_el0:                           // (value): the user thread pointer
    msr     tpidr_el0, x0
    ret

// void arch_fp_save(area), arch_fp_restore(area): a thread's FP/SIMD state: q0 to q31, then FPSR and FPCR (528 bytes). The kernel is built
// without FP, so the registers hold the user's state from the entry to the exit.
.arch_extension fp

.globl arch_fp_save
arch_fp_save:
    stp     q0, q1, [x0, #0]
    stp     q2, q3, [x0, #32]
    stp     q4, q5, [x0, #64]
    stp     q6, q7, [x0, #96]
    stp     q8, q9, [x0, #128]
    stp     q10, q11, [x0, #160]
    stp     q12, q13, [x0, #192]
    stp     q14, q15, [x0, #224]
    stp     q16, q17, [x0, #256]
    stp     q18, q19, [x0, #288]
    stp     q20, q21, [x0, #320]
    stp     q22, q23, [x0, #352]
    stp     q24, q25, [x0, #384]
    stp     q26, q27, [x0, #416]
    stp     q28, q29, [x0, #448]
    stp     q30, q31, [x0, #480]
    mrs     x1, fpsr
    mrs     x2, fpcr
    add     x3, x0, #512
    stp     x1, x2, [x3]
    ret
.globl arch_fp_restore
arch_fp_restore:
    ldp     q0, q1, [x0, #0]
    ldp     q2, q3, [x0, #32]
    ldp     q4, q5, [x0, #64]
    ldp     q6, q7, [x0, #96]
    ldp     q8, q9, [x0, #128]
    ldp     q10, q11, [x0, #160]
    ldp     q12, q13, [x0, #192]
    ldp     q14, q15, [x0, #224]
    ldp     q16, q17, [x0, #256]
    ldp     q18, q19, [x0, #288]
    ldp     q20, q21, [x0, #320]
    ldp     q22, q23, [x0, #352]
    ldp     q24, q25, [x0, #384]
    ldp     q26, q27, [x0, #416]
    ldp     q28, q29, [x0, #448]
    ldp     q30, q31, [x0, #480]
    add     x3, x0, #512
    ldp     x1, x2, [x3]
    msr     fpsr, x1
    msr     fpcr, x2
    ret

// The random source (core/Random.swift). uint64_t arch_rndr(uint64_t *out): 1 with RNDR's value stored, 0 if it answered nothing (Z set)
// ten times. uint64_t arch_isar0(): ID_AA64ISAR0_EL1, whose bits 60-63 say whether RNDR exists.
.section .text
.globl arch_rndr
arch_rndr:
    mov     x2, #10
1:  mrs     x1, s3_3_c2_c4_0                  // RNDR
    b.ne    2f
    subs    x2, x2, #1
    b.ne    1b
    mov     x0, #0
    ret
2:  str     x1, [x0]
    mov     x0, #1
    ret
.globl arch_isar0
arch_isar0:
    mrs     x0, id_aa64isar0_el1
    ret
// uint64_t arch_random_state(void): 64 zeroed bytes the generator keeps across Kernel.boot (its key and counter).
.globl arch_random_state
arch_random_state:
    adrp    x0, random_state
    add     x0, x0, :lo12:random_state
    ret
.section .bss.random_state, "aw", %nobits
.balign 64
random_state:
    .skip   64
