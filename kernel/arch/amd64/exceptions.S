// amd64 exception entry. Assembly because it is the CPU's interrupt
// interface: IDT/TSS formats, per-vector stubs, iretq, SYSCALL/SYSRET.
//
// Every vector has a 16-byte stub that pushes a zero error code if the CPU
// didn't, then the vector number, and joins isr_common, which completes an
// arch_exception_frame_t (see kernel.h) and calls arch_exception.
//
// From user mode (the saved CS has RPL 3) the CPU has already switched to
// the TSS's RSP0 (the thread's kernel stack top) and the entry swaps GS to
// the kernel's (swapgs); returning there swaps it back. While in the
// kernel GS_BASE is the PerCpu record and KERNEL_GS_BASE the user's; in
// user mode the other way round.
//
// Four vectors run on stacks of their own (IST), because they can arrive
// where neither the stack nor GS can be trusted: NMI (IST1), #DF (IST2),
// #MC (IST3) and #DB (IST4). NMI, #DF and #MC can interrupt an entry or
// exit between its first instruction and its swapgs, so the saved CS
// doesn't say which GS is loaded: they save GS_BASE, load this CPU's
// PerCpu (kept at the base of each of its IST stacks) and put it back
// after (Zircon's NMI entry). A #DB pending from MOV SS or POP SS is
// delivered after the SYSCALL that follows, at syscall_entry's first
// instruction, in ring 0 on the user's rsp and GS (CVE-2018-8897); a
// user watchpoint arms one. One from the kernel is always such a
// watchpoint hit, so its stub resets DR6 and returns, touching nothing
// else; one from user mode moves to the thread's kernel stack and goes on
// as any exception from user mode, which may block.

#include "stack.h"

#define KERNEL_CS   0x08
#define USER_DS     0x23
#define USER_CS64   0x2b
#define SYSCALL_VECTOR 0x100
#define TSS_SEL     0x30
#define IST_STACK_SIZE CROI_KERNEL_STACK_SIZE  // aligned to it: the PerCpu is at the base
#define MSR_GS_BASE 0xc0000101

.macro PUSH_REGS
    pushq   %rax
    pushq   %rbx
    pushq   %rcx
    pushq   %rdx
    pushq   %rsi
    pushq   %rdi
    pushq   %rbp
    pushq   %r8
    pushq   %r9
    pushq   %r10
    pushq   %r11
    pushq   %r12
    pushq   %r13
    pushq   %r14
    pushq   %r15
.endm

.macro POP_REGS
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %r11
    popq    %r10
    popq    %r9
    popq    %r8
    popq    %rbp
    popq    %rdi
    popq    %rsi
    popq    %rdx
    popq    %rcx
    popq    %rbx
    popq    %rax
.endm

// AC off in the handler (review fix: interrupt and exception gates don't
// clear it, so user code that set AC, or an interrupt inside a stac
// window, ran the kernel with SMAP off, and a switch from there carried
// it to the next thread). iretq restores the interrupted AC.
.macro CLAC_IF_PROTECTED
    cmpb    $0, croi_user_protection(%rip)
    je      103f
    clac
103:
.endm

.section .text.isr, "ax", @progbits

.balign 16
isr_stubs:
.set vector, 0
.rept 256
    .balign 16
    // Vectors 8, 10-14, 17, 21, 29 and 30 push an error code.
    .if !((vector == 8) || ((vector >= 10) && (vector <= 14)) || (vector == 17) || (vector == 21) || (vector == 29) || (vector == 30))
    pushq   $0
    .endif
    pushq   $vector
    .if vector == 1
    jmp     debug_entry
    .elseif (vector == 2) || (vector == 8) || (vector == 18)
    jmp     paranoid_entry
    .else
    jmp     isr_common
    .endif
    .set vector, vector + 1
.endr

isr_common:
    testb   $3, 24(%rsp)            // the interrupted CS: from user mode?
    jz      isr_common_gs
    swapgs
isr_common_gs:
    CLAC_IF_PROTECTED
    PUSH_REGS
    // The CPU aligned rsp to 16 before its 5 pushes; with ours that makes 22
    // quadwords, so rsp is 16-byte aligned for the call.
    mov     %rsp, %rdi
    cld
    call    arch_exception
    POP_REGS
    add     $16, %rsp               // vector, error code
    testb   $3, 8(%rsp)             // back to user mode?
    jz      2f
    swapgs
2:  iretq

// #DB, on IST4 (see the top).
debug_entry:
    testb   $3, 24(%rsp)
    jnz     1f
    // From the kernel: a user watchpoint hit by a user copy or pending
    // from MOV SS. Nothing to tell anyone: DR6 reset, back.
    pushq   %rax
    mov     $0xffff0ff0, %eax
    mov     %rax, %dr6
    popq    %rax
    add     $16, %rsp               // vector, error code
    iretq
1:  // From user mode: the frame (vector, error code and the CPU's five)
    // moves to the thread's kernel stack top, where RSP0 would have put
    // it, since the handler may block and IST4 is this CPU's.
    swapgs
    pushq   %rax
    pushq   %rcx
    mov     %gs:CROI_PERCPU_KERNEL_SP, %rax
    sub     $(7 * 8), %rax
    .irp i, 0, 1, 2, 3, 4, 5, 6
    mov     (16 + \i * 8)(%rsp), %rcx
    mov     %rcx, (\i * 8)(%rax)
    .endr
    mov     8(%rsp), %rcx           // the user's rax and rcx, below it
    mov     %rcx, -8(%rax)
    mov     (%rsp), %rcx
    mov     %rcx, -16(%rax)
    lea     -16(%rax), %rsp
    popq    %rcx
    popq    %rax
    jmp     isr_common_gs

// NMI (IST1), #DF (IST2), #MC (IST3): GS_BASE saved in rbx (callee-saved,
// so it survives the call), this CPU's PerCpu loaded from its IST stack's
// base (0 there before the CPU has its own: GS left as it is), and put
// back before the return. No swapgs either way.
paranoid_entry:
    CLAC_IF_PROTECTED
    PUSH_REGS
    mov     $MSR_GS_BASE, %ecx
    rdmsr
    shl     $32, %rdx
    or      %rdx, %rax
    mov     %rax, %rbx
    mov     %rsp, %rax
    and     $-IST_STACK_SIZE, %rax
    mov     (%rax), %rax
    test    %rax, %rax
    jz      1f
    mov     %rax, %rdx
    shr     $32, %rdx
    wrmsr
1:  mov     %rsp, %rdi
    cld
    call    arch_exception
    mov     %rbx, %rax
    mov     %rbx, %rdx
    shr     $32, %rdx
    mov     $MSR_GS_BASE, %ecx
    wrmsr
    POP_REGS
    add     $16, %rsp               // vector, error code
    iretq

// SYSCALL from user mode: rcx = return rip, r11 = rflags, rax = number,
// arguments in rdi, rsi, rdx, r10, r8, r9. Interrupts are masked (FMASK).
// Builds the same frame as an interrupt (vector SYSCALL_VECTOR) on the
// thread's kernel stack, calls arch_syscall, and returns with sysretq. The
// rip it returns to is the one SYSCALL saved, so it is canonical (Swift
// must keep it so if it ever changes it).
.section .text.syscall_entry, "ax", @progbits
.globl syscall_entry
.type syscall_entry, @function
syscall_entry:
    swapgs
    mov     %rsp, %gs:CROI_PERCPU_USER_SP
    mov     %gs:CROI_PERCPU_KERNEL_SP, %rsp
    pushq   $USER_DS                // ss
    pushq   %gs:CROI_PERCPU_USER_SP // rsp
    pushq   %r11                    // rflags
    pushq   $USER_CS64              // cs
    pushq   %rcx                    // rip
    pushq   $0                      // error code
    pushq   $SYSCALL_VECTOR
    pushq   %rax
    pushq   %rbx
    pushq   %rcx
    pushq   %rdx
    pushq   %rsi
    pushq   %rdi
    pushq   %rbp
    pushq   %r8
    pushq   %r9
    pushq   %r10
    pushq   %r11
    pushq   %r12
    pushq   %r13
    pushq   %r14
    pushq   %r15
    mov     %rsp, %rdi
    cld
    call    arch_syscall
    cli
    popq    %r15
    popq    %r14
    popq    %r13
    popq    %r12
    popq    %r11
    popq    %r10
    popq    %r9
    popq    %r8
    popq    %rbp
    popq    %rdi
    popq    %rsi
    popq    %rdx
    popq    %rcx
    popq    %rbx
    popq    %rax
    add     $16, %rsp               // vector, error code
    mov     0(%rsp), %rcx           // rip
    mov     16(%rsp), %r11          // rflags
    mov     24(%rsp), %rsp          // the user stack
    swapgs
    sysretq
.size syscall_entry, . - syscall_entry

// void arch_enter_user(pc, sp, arg0, arg1, arg2, kernel_top)
.globl arch_enter_user
.type arch_enter_user, @function
arch_enter_user:
    cli
    mov     %r9, %rsp
    pushq   $USER_DS                // ss
    pushq   %rsi                    // rsp
    pushq   $0x202                  // rflags: IF
    pushq   $USER_CS64              // cs
    pushq   %rdi                    // rip
    mov     %rdx, %rdi
    mov     %rcx, %rsi
    mov     %r8, %rdx
    xor     %eax, %eax
    xor     %ebx, %ebx
    xor     %ecx, %ecx
    xor     %ebp, %ebp
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    xor     %r10d, %r10d
    xor     %r11d, %r11d
    xor     %r12d, %r12d
    xor     %r13d, %r13d
    xor     %r14d, %r14d
    xor     %r15d, %r15d
    swapgs
    iretq
.size arch_enter_user, . - arch_enter_user

// void arch_syscall_init(void): EFER.SCE; STAR kernel CS 0x08 (SS 0x10),
// SYSRET base 0x18 (CS 0x28 | 3, SS 0x20 | 3); LSTAR; FMASK clears IF,
// DF, TF and AC on entry.
.globl arch_syscall_init
.type arch_syscall_init, @function
arch_syscall_init:
    mov     $0xc0000080, %ecx       // EFER
    rdmsr
    or      $1, %eax                // SCE
    wrmsr
    mov     $0xc0000081, %ecx       // STAR
    xor     %eax, %eax
    mov     $((0x18 | 3) << 16 | KERNEL_CS), %edx
    wrmsr
    mov     $0xc0000082, %ecx       // LSTAR
    lea     syscall_entry(%rip), %rax
    mov     %rax, %rdx
    shr     $32, %rdx
    wrmsr
    mov     $0xc0000083, %ecx       // CSTAR: SYSCALL from 32-bit mode (AMD)
    lea     syscall_compat_refused(%rip), %rax
    mov     %rax, %rdx
    shr     $32, %rdx
    wrmsr
    mov     $0x174, %ecx            // SYSENTER_CS 0: SYSENTER raises #GP
    xor     %eax, %eax
    xor     %edx, %edx
    wrmsr
    mov     $0x175, %ecx            // SYSENTER_ESP, SYSENTER_EIP: 0
    wrmsr
    mov     $0x176, %ecx
    wrmsr
    mov     $0xc0000084, %ecx       // FMASK
    mov     $((1 << 9) | (1 << 10) | (1 << 8) | (1 << 18)), %eax
    xor     %edx, %edx
    wrmsr
    mov     $0xc0000102, %ecx       // KERNEL_GS_BASE: the user's GS, 0
    xor     %eax, %eax
    xor     %edx, %edx
    wrmsr
    mov     $0xc0000100, %ecx       // FS_BASE: 0, as the scheduler assumes
    wrmsr
    ret
.size arch_syscall_init, . - arch_syscall_init

// CSTAR's target: there is no 32-bit user mode (its code segment isn't
// present), so this only runs if something got there anyway. It touches
// neither the stack (the user's) nor GS: NOT_SUPPORTED, back to the
// caller (Linux's ignore_sysret).
.section .text.syscall_compat_refused, "ax", @progbits
syscall_compat_refused:
    mov     $-2, %eax
    sysretl

// void arch_init_exceptions(void)
.section .text.arch_init_exceptions, "ax", @progbits
.globl arch_init_exceptions
.type arch_init_exceptions, @function
arch_init_exceptions:
    // IDT: 256 interrupt gates (present, DPL 0, type 0xE) to the stubs.
    // NMI (2), #DF (8), #MC (18) and #DB (1) switch to IST1-4. #BP (3) is
    // DPL 3, so a user int3 is a breakpoint exception rather than a #GP
    // (K7d).
    lea     idt(%rip), %rdi
    lea     isr_stubs(%rip), %rsi
    xor     %ecx, %ecx
1:  mov     %rsi, %rax
    movw    %ax, 0(%rdi)            // offset 15:0
    movw    $KERNEL_CS, 2(%rdi)
    movb    $0, 4(%rdi)             // IST index (below)
    movb    $0x8e, 5(%rdi)
    cmp     $3, %ecx
    jne     2f
    movb    $0xee, 5(%rdi)          // DPL 3
2:  shr     $16, %rax
    movw    %ax, 6(%rdi)            // offset 31:16
    shr     $16, %rax
    movl    %eax, 8(%rdi)           // offset 63:32
    movl    $0, 12(%rdi)
    add     $16, %rdi
    add     $16, %rsi
    inc     %ecx
    cmp     $256, %ecx
    jb      1b
    lea     idt(%rip), %rdi
    movb    $1, (2 * 16 + 4)(%rdi)  // NMI
    movb    $2, (8 * 16 + 4)(%rdi)  // #DF
    movb    $3, (18 * 16 + 4)(%rdi) // #MC
    movb    $4, (1 * 16 + 4)(%rdi)  // #DB

    // TSS: IST1-4 = the boot stacks' tops; no I/O bitmap.
    lea     tss(%rip), %rdi
    lea     ist_stacks(%rip), %rax
    .irp n, 0, 1, 2, 3
    add     $IST_STACK_SIZE, %rax
    mov     %rax, (36 + \n * 8)(%rdi)
    .endr
    movw    $104, 102(%rdi)         // I/O map base = sizeof(TSS)

    // 64-bit TSS descriptor at selector 0x30 of the boot GDT.
    lea     gdt_tss(%rip), %rsi
    mov     %rdi, %rax
    mov     $103, %rdx              // limit
    mov     %rax, %rcx
    and     $0xffffff, %rcx
    shl     $16, %rcx
    or      %rcx, %rdx              // base 23:0
    mov     $0x89, %rcx             // present, 64-bit TSS (available)
    shl     $40, %rcx
    or      %rcx, %rdx
    mov     %rax, %rcx
    shr     $24, %rcx
    and     $0xff, %rcx
    shl     $56, %rcx
    or      %rcx, %rdx              // base 31:24
    mov     %rdx, 0(%rsi)
    shr     $32, %rax
    mov     %rax, 8(%rsi)           // base 63:32

    lidt    idt_pointer(%rip)
    mov     $TSS_SEL, %ax
    ltr     %ax
    mov     %cr4, %rax              // CR4.MCE: a machine check is #MC, not a shutdown
    or      $(1 << 6), %rax
    mov     %rax, %cr4
    ret
.size arch_init_exceptions, . - arch_init_exceptions

// void arch_breakpoint(void)
.globl arch_breakpoint
.type arch_breakpoint, @function
arch_breakpoint:
    int3
    ret
.size arch_breakpoint, . - arch_breakpoint

// uint64_t arch_read_cr2(void)
.globl arch_read_cr2
.type arch_read_cr2, @function
arch_read_cr2:
    mov     %cr2, %rax
    ret
.size arch_read_cr2, . - arch_read_cr2

// The descriptor holds an absolute (relocated) address, so it is writable data.
.section .data.idt_pointer, "aw", @progbits
.balign 16
.globl idt_pointer
.hidden idt_pointer
idt_pointer:
    .word   256 * 16 - 1
    .quad   idt

.section .bss.idt, "aw", @nobits
.balign 4096
idt:
    .skip   256 * 16
.balign 16
tss:
    .skip   104
// The boot CPU's IST stacks until it has its own (CpuStacks): NMI, #DF,
// #MC, #DB. Each aligned to its size, its base word 0 (no PerCpu yet).
.balign IST_STACK_SIZE
ist_stacks:
    .skip   4 * IST_STACK_SIZE

#define GDT_SIZE    (8 * 8)         // 6 segments + the 16-byte TSS descriptor
#define TSS_SIZE    104
#define IOPB_SIZE   8192                // one bit per port; a trailing 0xFF byte follows

// void arch_install_cpu_descriptors(void *gdt, void *tss, const uint64_t ists[4])
// This CPU's own GDT (a copy of the boot one) and TSS, with IST1-4 (NMI,
// #DF, #MC, #DB) on its own stacks. gdt: GDT_SIZE bytes, tss: TSS_SIZE +
// IOPB_SIZE + 1 bytes (8297).
.section .text.arch_install_cpu_descriptors, "ax", @progbits
.globl arch_install_cpu_descriptors
.type arch_install_cpu_descriptors, @function
arch_install_cpu_descriptors:
    // GDT: the six segment descriptors from the boot GDT.
    push    %rdi
    push    %rsi
    lea     gdt(%rip), %rsi
    mov     $(6 * 8), %ecx
    rep movsb
    pop     %rsi
    pop     %rdi
    // TSS: zeroed, IST1, then an I/O permission bitmap denying every
    // port (IoPorts loads a process's into it at a switch).
    push    %rdi
    mov     %rsi, %rdi
    xor     %eax, %eax
    mov     $TSS_SIZE, %ecx
    rep stosb
    mov     $0xff, %eax
    mov     $(IOPB_SIZE + 1), %ecx
    rep stosb
    pop     %rdi
    .irp n, 0, 1, 2, 3
    mov     (\n * 8)(%rdx), %rax
    mov     %rax, (36 + \n * 8)(%rsi)  // IST1-4
    .endr
    movw    $TSS_SIZE, 102(%rsi)    // I/O map base: right after the TSS
    // TSS descriptor at 0x30 (limit covers the bitmap and its 0xFF byte).
    mov     %rsi, %rax
    mov     $(TSS_SIZE + IOPB_SIZE), %rdx
    mov     %rax, %rcx
    and     $0xffffff, %rcx
    shl     $16, %rcx
    or      %rcx, %rdx
    mov     $0x89, %rcx
    shl     $40, %rcx
    or      %rcx, %rdx
    mov     %rax, %rcx
    shr     $24, %rcx
    and     $0xff, %rcx
    shl     $56, %rcx
    or      %rcx, %rdx
    mov     %rdx, 0x30(%rdi)
    shr     $32, %rax
    mov     %rax, 0x38(%rdi)
    // Load it: lgdt from a descriptor on the stack, reload CS/DS/ES/SS
    // (FS/GS are untouched: GS holds the per-CPU base), then the TR.
    sub     $16, %rsp
    movw    $(GDT_SIZE - 1), (%rsp)
    mov     %rdi, 2(%rsp)
    lgdt    (%rsp)
    add     $16, %rsp
    lea     1f(%rip), %rax
    pushq   $0x08
    pushq   %rax
    lretq
1:  mov     $0x10, %eax
    mov     %eax, %ds
    mov     %eax, %es
    mov     %eax, %ss
    mov     $TSS_SEL, %ax
    ltr     %ax
    ret
.size arch_install_cpu_descriptors, . - arch_install_cpu_descriptors

// uint64_t arch_ist1_top(void): IST1 of the TSS this CPU has loaded.
.globl arch_ist1_top
.type arch_ist1_top, @function
arch_ist1_top:
    sub     $16, %rsp
    sgdt    (%rsp)
    mov     2(%rsp), %rcx           // GDT base
    add     $16, %rsp
    str     %ax
    movzwl  %ax, %eax
    add     %rax, %rcx              // TSS descriptor
    mov     (%rcx), %rax
    mov     %rax, %rdx
    shr     $16, %rdx
    and     $0xffffff, %rdx         // base 23:0
    mov     %rax, %rsi
    shr     $56, %rsi
    shl     $24, %rsi               // base 31:24
    or      %rsi, %rdx
    mov     8(%rcx), %rsi
    shl     $32, %rsi               // base 63:32
    or      %rsi, %rdx
    mov     36(%rdx), %rax
    ret
.size arch_ist1_top, . - arch_ist1_top
