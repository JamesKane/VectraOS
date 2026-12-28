// SPDX-License-Identifier: BSD-2-Clause
// Entry, segment loading and 256 interrupt stubs. QEMU q35.

    .section .text.entry, "ax"
    .global _start
_start:
    cli
    cld
    leaq stack_top(%rip), %rsp
    call proof_main

    .text
// load_tables(const void *gdt_descriptor, const void *idt_descriptor)
    .global load_tables
load_tables:
    lgdt (%rdi)
    lidt (%rsi)
    pushq $0x08
    leaq 1f(%rip), %rax
    pushq %rax
    lretq
1:  movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    movw %ax, %fs
    movw %ax, %gs
    ret

// Stub n is at interrupt_stubs + 16 * n. It leaves (vector, error) on the stack.
    .balign 16
    .global interrupt_stubs
interrupt_stubs:
    .set vector, 0
    .rept 256
    .balign 16
    .if !(vector == 8 || (vector >= 10 && vector <= 14) || vector == 17 || vector == 21 || vector == 29 || vector == 30)
    pushq $0
    .endif
    pushq $vector
    jmp interrupt_common
    .set vector, vector + 1
    .endr

interrupt_common:
    pushq %rax
    pushq %rcx
    pushq %rdx
    pushq %rsi
    pushq %rdi
    pushq %r8
    pushq %r9
    pushq %r10
    pushq %r11
    movq 72(%rsp), %rdi     // vector
    movq 80(%rsp), %rsi     // error code
    movq 88(%rsp), %rdx     // instruction pointer
    cld
    // 5 words from the processor, 2 from the stub, 9 saved: aligned to 16.
    call interrupt
    popq %r11
    popq %r10
    popq %r9
    popq %r8
    popq %rdi
    popq %rsi
    popq %rdx
    popq %rcx
    popq %rax
    addq $16, %rsp
    iretq

    .bss
    .balign 16
    .space 16384
stack_top:
