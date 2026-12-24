// The program of the domains smpstress starts one after another: a few instructions with no stack and no data of their own, which smpstress
// copies into one page every such domain maps (`smp_child_copy`). Assembly because it must be position independent and need nothing.
// Argument: the domain's number | its pages << 32. Its memory is at 0x2100000000: page p holds number * 256 + p in word 0 (written by
// smpstress before it ran), and page 0 the domain's handle to itself in word 1. It checks every page, leaves the complement in word 2 of each,
// checks those too, and ends its domain with 0x5a000000 + the number; with 1 + p if page p held anything else, 0x100 + p in the second pass.
//
// And smp_code_barrier, which a thread of smpstress calls before it runs instructions that were written while it ran: assembly because the
// barrier is an instruction (arm64 isb; amd64 a serializing one, cpuid).
//
// And smp_waiter, a thread that makes one call and ends, with no stack of its own, so that thousands need only their records: assembly because its
// stack pointer is a block of words they all read. Word 0 the call's number, 1 to 6 its arguments, 7 the status it is to answer, 8 how many were
// answered so, 9 how many otherwise.
    .text
#if defined(__aarch64__)
    .balign 4
child_start:
    and     x9, x0, #0xffffffff              // the number
    lsr     x10, x0, #32                     // pages
    mov     x11, #0x2100000000
    ldr     x12, [x11, #8]                   // the handle
    mov     x13, #0
1:  add     x14, x11, x13, lsl #12
    add     x15, x13, x9, lsl #8             // what page x13 holds
    ldr     x16, [x14]
    add     x1, x13, #1
    cmp     x16, x15
    b.ne    4f
    mvn     x15, x15
    str     x15, [x14, #16]
    add     x13, x13, #1
    cmp     x13, x10
    b.lo    1b
    mov     x13, #0
2:  add     x14, x11, x13, lsl #12
    add     x15, x13, x9, lsl #8
    mvn     x15, x15
    ldr     x16, [x14, #16]
    add     x1, x13, #0x100
    cmp     x16, x15
    b.ne    4f
    add     x13, x13, #1
    cmp     x13, x10
    b.lo    2b
    mov     x1, #0x5a000000
    add     x1, x1, x9
4:  mov     x0, x12
    mov     x8, #29                          // domain_kill(own, code): the thread ends as the call returns
    svc     #0
5:  b       5b
child_end:

// uint64_t smp_child_copy(uint64_t to): the instructions, copied to `to`; their size in bytes.
    .globl smp_child_copy
smp_child_copy:
    adr     x1, child_start
    adr     x2, child_end
    sub     x3, x2, x1
1:  ldr     w4, [x1], #4
    str     w4, [x0], #4
    cmp     x1, x2
    b.lo    1b
    mov     x0, x3
    ret

    .globl smp_code_barrier
smp_code_barrier:
    isb
    ret

    .arch_extension lse
    .globl smp_waiter
smp_waiter:
    mov     x9, sp
    ldr     x8, [x9]
    ldp     x0, x1, [x9, #8]
    ldp     x2, x3, [x9, #24]
    ldp     x4, x5, [x9, #40]
    svc     #0
    mov     x9, sp
    ldr     x10, [x9, #56]
    cmp     x0, x10
    cset    w11, ne
    add     x11, x9, x11, lsl #3
    add     x11, x11, #64
    mov     x12, #1
    ldadd   x12, xzr, [x11]
    mov     x0, #0
    mov     x8, #12                          // thread_exit(0)
    svc     #0
6:  b       6b
#else
child_start:
    mov     %edi, %r12d                      // the number
    mov     %rdi, %r13
    shr     $32, %r13                        // pages
    movabs  $0x2100000000, %rbx
    mov     8(%rbx), %rdi                    // the handle
    xor     %ebp, %ebp
1:  mov     %rbp, %r14
    shl     $12, %r14
    mov     %r12, %r15
    shl     $8, %r15
    add     %rbp, %r15                       // what page rbp holds
    lea     1(%rbp), %rsi
    cmp     %r15, (%rbx,%r14)
    jne     4f
    not     %r15
    mov     %r15, 16(%rbx,%r14)
    inc     %rbp
    cmp     %r13, %rbp
    jb      1b
    xor     %ebp, %ebp
2:  mov     %rbp, %r14
    shl     $12, %r14
    mov     %r12, %r15
    shl     $8, %r15
    add     %rbp, %r15
    not     %r15
    lea     0x100(%rbp), %rsi
    cmp     %r15, 16(%rbx,%r14)
    jne     4f
    inc     %rbp
    cmp     %r13, %rbp
    jb      2b
    lea     0x5a000000(%r12), %rsi
4:  mov     $29, %eax                        // domain_kill(own, code): the thread ends as the call returns
    syscall
5:  jmp     5b
child_end:

// uint64_t smp_child_copy(uint64_t to): the instructions, copied to `to`; their size in bytes.
    .globl smp_child_copy
smp_child_copy:
    lea     child_start(%rip), %rsi
    lea     child_end(%rip), %rcx
    sub     %rsi, %rcx
    mov     %rcx, %rax
    rep movsb
    ret

    .globl smp_code_barrier
smp_code_barrier:
    push    %rbx
    xor     %eax, %eax
    xor     %ecx, %ecx
    cpuid
    pop     %rbx
    ret

    .globl smp_waiter
smp_waiter:
    add     $8, %rsp                         // a thread starts as if called: 8 below the stack it was given
    mov     (%rsp), %rax
    mov     8(%rsp), %rdi
    mov     16(%rsp), %rsi
    mov     24(%rsp), %rdx
    mov     32(%rsp), %r10
    mov     40(%rsp), %r8
    mov     48(%rsp), %r9
    syscall
    xor     %ecx, %ecx
    cmp     56(%rsp), %rax
    setne   %cl
    lock incq 64(%rsp,%rcx,8)
    xor     %edi, %edi
    mov     $12, %eax                        // thread_exit(0)
    syscall
6:  jmp     6b
#endif
