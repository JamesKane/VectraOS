// SPDX-License-Identifier: BSD-2-Clause
// Entry from the boot stage (platform §3.3): long mode on the firmware's
// identity map, interrupts off, rdi = BootInfo. Nothing before the jump to the
// high map uses an address that needs a relocation.

#include "cpu.h"

    .section .text.entry, "ax"
    .global _start
_start:
    cli
    cld
    movq %rdi, %r15
    leaq boot_stack_top(%rip), %rsp
    call early_tables           // returns the new root
    movq %rax, %cr3

    // high = physical - region + KERNEL_BASE; BootInfo is at region + 64 KiB.
    leaq -0x10000(%r15), %r14
    movabsq $0xffffffff80000000, %r13
    leaq 1f(%rip), %rax
    subq %r14, %rax
    addq %r13, %rax
    jmpq *%rax

1:  leaq boot_stack_top(%rip), %rsp
    xorl %ebp, %ebp
    call early_traps
    leaq 0x10000(%r13), %rdi
    call kernel_main
2:  hlt
    jmp 2b

// load_tables(const void *gdt_descriptor, const void *idt_descriptor)
    .text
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

// Stub n is at interrupt_stubs + 16 * n: an error code (0 where the processor
// pushes none) and the vector, then the common entry.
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

// On the stack: 0 vector, 8 error, 16 rip, 24 cs, 32 rflags, 40 rsp, 48 ss.
interrupt_common:
    // Every flag cleared: an interrupt leaves the program's DF and AC set, and
    // AC would lift SMAP. (CLAC is not in the baseline.)
    pushq $2
    popfq
    testb $3, 24(%rsp)
    jz from_kernel

    // From user mode: every register into the current thread's frame.
    swapgs
    pushq %rax
    movq %gs:CPU_REGS, %rax
    movq %rbx, 8(%rax)
    movq %rcx, 16(%rax)
    movq %rdx, 24(%rax)
    movq %rsi, 32(%rax)
    movq %rdi, 40(%rax)
    movq %rbp, 48(%rax)
    movq %r8, 56(%rax)
    movq %r9, 64(%rax)
    movq %r10, 72(%rax)
    movq %r11, 80(%rax)
    movq %r12, 88(%rax)
    movq %r13, 96(%rax)
    movq %r14, 104(%rax)
    movq %r15, 112(%rax)
    popq %rbx
    movq %rbx, 0(%rax)
    movq 40(%rsp), %rbx
    movq %rbx, 120(%rax)
    movq 16(%rsp), %rbx
    movq %rbx, 128(%rax)
    movq 32(%rsp), %rbx
    movq %rbx, 136(%rax)
    movq 0(%rsp), %rdi
    movq 8(%rsp), %rsi
    movq %cr2, %rdx
    movq %gs:CPU_STACK, %rsp
    xorl %ebp, %ebp
    call trap_user

// In the kernel: an interrupt that ends a wait, or a bug.
from_kernel:
    pushq %rax
    pushq %rcx
    pushq %rdx
    pushq %rsi
    pushq %rdi
    pushq %r8
    pushq %r9
    pushq %r10
    pushq %r11
    movq 72(%rsp), %rdi         // vector
    movq 80(%rsp), %rsi         // error code
    movq 88(%rsp), %rdx         // instruction pointer
    movq %cr2, %rcx
    call trap_kernel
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

// The SYSCALL instruction: rcx holds the return address and r11 the flags.
    .global syscall_entry
syscall_entry:
    swapgs
    movq %rsp, %gs:CPU_SCRATCH
    movq %gs:CPU_REGS, %rsp
    movq %rax, 0(%rsp)
    movq %rbx, 8(%rsp)
    movq %rcx, 16(%rsp)
    movq %rdx, 24(%rsp)
    movq %rsi, 32(%rsp)
    movq %rdi, 40(%rsp)
    movq %rbp, 48(%rsp)
    movq %r8, 56(%rsp)
    movq %r9, 64(%rsp)
    movq %r10, 72(%rsp)
    movq %r11, 80(%rsp)
    movq %r12, 88(%rsp)
    movq %r13, 96(%rsp)
    movq %r14, 104(%rsp)
    movq %r15, 112(%rsp)
    movq %gs:CPU_SCRATCH, %rax
    movq %rax, 120(%rsp)
    movq %rcx, 128(%rsp)
    movq %r11, 136(%rsp)
    movq %gs:CPU_STACK, %rsp
    xorl %ebp, %ebp
    call trap_syscall

// machine_return(const struct user_regs *, stack top): into user mode.
    .global machine_return
machine_return:
    cli
    movq %rsi, %rsp
    pushq $SEL_USER_DATA
    pushq 120(%rdi)
    pushq 136(%rdi)
    pushq $SEL_USER_CODE
    pushq 128(%rdi)
    movq 0(%rdi), %rax
    movq 8(%rdi), %rbx
    movq 16(%rdi), %rcx
    movq 24(%rdi), %rdx
    movq 32(%rdi), %rsi
    movq 48(%rdi), %rbp
    movq 56(%rdi), %r8
    movq 64(%rdi), %r9
    movq 72(%rdi), %r10
    movq 80(%rdi), %r11
    movq 88(%rdi), %r12
    movq 96(%rdi), %r13
    movq 104(%rdi), %r14
    movq 112(%rdi), %r15
    movq 40(%rdi), %rdi
    swapgs
    iretq

// machine_start_running(stack): onto the stack and into the loop.
    .global machine_start_running
machine_start_running:
    movq %rdi, %rsp
    xorl %ebp, %ebp
    call kernel_run

// A started core, from the trampoline: rdi index, rsi the kernel's root, rdx
// its stack. The stack is mapped in that root only.
    .global secondary_entry
secondary_entry:
    movq %rsi, %cr3
    movq %rdx, %rsp
    xorl %ebp, %ebp
    call secondary_start

// Copied to the start page: a core enters it in real mode at its first byte,
// with cs holding the page. It goes to long mode on the early tables.
    .section .rodata
    .global trampoline_start
    .global trampoline_end
    .balign 16
    .code16
trampoline_start:
    cli
    cld
    movw %cs, %ax
    movw %ax, %ds
    movzwl %ax, %ebx
    shll $4, %ebx               // the page's physical address
    leal (trampoline_gdt - trampoline_start)(%ebx), %eax
    movl %eax, (trampoline_gdtr - trampoline_start + 2)
    leal (trampoline_long - trampoline_start)(%ebx), %eax
    movl %eax, (trampoline_far - trampoline_start)
    lgdtl (trampoline_gdtr - trampoline_start)
    movl $0x620, %eax           // PAE, OSFXSR, OSXMMEXCPT
    movl %eax, %cr4
    movl (TRAMPOLINE_PARAMS), %eax
    movl %eax, %cr3
    movl $0xc0000080, %ecx      // EFER: long mode, no-execute
    rdmsr
    orl $0x900, %eax
    wrmsr
    movl $0x80010023, %eax      // paging, write protect, NE, MP, protection
    movl %eax, %cr0
    ljmpl *(trampoline_far - trampoline_start)
    .code64
trampoline_long:
    movw $SEL_KERNEL_DATA, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    movl %ebx, %ebx
    movq TRAMPOLINE_PARAMS + 8(%rbx), %rsi
    movq TRAMPOLINE_PARAMS + 16(%rbx), %rdx
    movq TRAMPOLINE_PARAMS + 24(%rbx), %rdi
    movq TRAMPOLINE_PARAMS + 32(%rbx), %rax
    jmpq *%rax
    .balign 8
trampoline_gdt:
    .quad 0, 0x00af9a000000ffff, 0x00cf92000000ffff
trampoline_gdtr:
    .word 23
    .long 0
trampoline_far:
    .long 0
    .word SEL_KERNEL_CODE
trampoline_end:

// machine_warm_enter(rdi from, rsi length, rdx region, rcx entry, r8 info,
// r9 the code's address, and on the stack the root): onto tables that map the
// code at its own address, then the copied code. Every interrupt is off, and no
// stack is used past here.
    .text
    .global machine_warm_enter
machine_warm_enter:
    cli
    cld
    movq 8(%rsp), %rax
    movq %rax, %cr3
    jmpq *%r9

// Copied to a frame outside the kernel region, which it overwrites: position
// independent, and reached at its physical address.
    .section .rodata
    .balign 16
    .global warm_code_start
    .global warm_code_end
warm_code_start:
    movq %rcx, %r10             // entry
    movq %rsi, %rcx             // the image's length
    movq %rdi, %rsi
    movq %rdx, %rdi
    shrq $3, %rcx
    rep movsq
    leaq 0x7f0000(%rdx), %rcx   // the panic record, which is kept
    subq %rdi, %rcx
    shrq $3, %rcx
    xorl %eax, %eax
    rep stosq
    movq %cr4, %rax             // every translation, the global ones too
    movq %rax, %rcx
    andq $~0x80, %rcx
    movq %rcx, %cr4
    movq %rax, %cr4
    movq %r8, %rdi
    jmpq *%r10
warm_code_end:

// fp_save(area), fp_load(area).
    .text
    .global fp_save
fp_save:
    movl $7, %eax               // x87, SSE, AVX
    xorl %edx, %edx
    xsave64 (%rdi)
    ret
    .global fp_load
fp_load:
    movl $7, %eax
    xorl %edx, %edx
    xrstor64 (%rdi)
    ret

    .bss
    .balign 16
    .space 16384
boot_stack_top:
