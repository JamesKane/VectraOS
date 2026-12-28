// SPDX-License-Identifier: BSD-2-Clause
// Entry and the exception table. QEMU virt, EL1.

    .section .text.entry, "ax"
    .global _start
_start:
    msr daifset, #0xf
    adrp x0, stack_top
    add x0, x0, :lo12:stack_top
    msr spsel, #1
    mov sp, x0
    adrp x0, vectors
    add x0, x0, :lo12:vectors
    msr vbar_el1, x0
    isb
    bl proof_main

// A vector that must not be taken: report its number, never return.
.macro unexpected n
    .balign 0x80
    mov x0, #\n
    mrs x1, esr_el1
    mrs x2, elr_el1
    bl unexpected_exception
.endm

    .text
    .balign 0x800
vectors:
    unexpected 0
    unexpected 1
    unexpected 2
    unexpected 3
    unexpected 4            // synchronous, this level
    .balign 0x80
    b irq_entry             // IRQ, this level
    unexpected 6
    unexpected 7
    unexpected 8
    unexpected 9
    unexpected 10
    unexpected 11
    unexpected 12
    unexpected 13
    unexpected 14
    unexpected 15

// The registers a C function may change, and the link register.
irq_entry:
    sub sp, sp, #192
    stp x0, x1, [sp, #0]
    stp x2, x3, [sp, #16]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    stp x8, x9, [sp, #64]
    stp x10, x11, [sp, #80]
    stp x12, x13, [sp, #96]
    stp x14, x15, [sp, #112]
    stp x16, x17, [sp, #128]
    stp x18, x29, [sp, #144]
    str x30, [sp, #160]
    bl irq
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x16, x17, [sp, #128]
    ldp x18, x29, [sp, #144]
    ldr x30, [sp, #160]
    add sp, sp, #192
    eret

    .bss
    .balign 16
    .space 16384
stack_top:
