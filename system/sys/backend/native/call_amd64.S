// The user side of a system call, amd64: `ath_call(block)` loads the call number and six arguments from block[0..6], makes the call, and
// stores the status and four results into block[0..4]. Assembly because Swift has no `syscall`. It saves and restores the callee-saved
// registers itself: the ipc calls may clobber them (the short frame, abi.h), and its Swift caller may not assume they do.
    .text
    .globl ath_call
ath_call:
    push    %rbx
    push    %rbp
    push    %r12
    push    %r13
    push    %r14
    push    %r15
    push    %rdi
    mov     (%rdi), %rax
    mov     48(%rdi), %r9
    mov     40(%rdi), %r8
    mov     32(%rdi), %r10
    mov     24(%rdi), %rdx
    mov     16(%rdi), %rsi
    mov     8(%rdi), %rdi
    syscall
    pop     %rcx
    mov     %rax, (%rcx)
    mov     %rdi, 8(%rcx)
    mov     %rsi, 16(%rcx)
    mov     %rdx, 24(%rcx)
    mov     %r8, 32(%rcx)
    pop     %r15
    pop     %r14
    pop     %r13
    pop     %r12
    pop     %rbp
    pop     %rbx
    ret

// uint64_t ath_thread_word(void): the word the thread pointer points at.
    .globl ath_thread_word
ath_thread_word:
    mov     %fs:0, %rax
    ret

// void ath_touch(uint64_t address): a load the compiler cannot drop (a deliberate fault).
    .globl ath_touch
ath_touch:
    mov     (%rdi), %rax
    ret

    .globl _start
_start:
    and     $-16, %rsp                  // entered as if called (rsp + 8 aligned): align, so the call below makes user_main's entry right
    call    user_main                    // rdi: the domain's handle; the stack is the kernel's
1:  jmp     1b

// uint64_t ath_inb(uint64_t port), void ath_outb(uint64_t port, uint64_t value): port I/O, which a domain may do on the ports a lease gave it
// (lease op 18 PORTS); any other port is a general-protection fault, reported to the domain's fault endpoint.
    .globl ath_inb
ath_inb:
    mov     %edi, %edx
    xor     %eax, %eax
    in      %dx, %al
    ret
    .globl ath_outb
ath_outb:
    mov     %edi, %edx
    mov     %esi, %eax
    out     %al, %dx
    ret

// The 16- and 32-bit forms, for the same ports.
    .globl ath_inw
ath_inw:
    mov     %edi, %edx
    xor     %eax, %eax
    in      %dx, %ax
    ret
    .globl ath_outw
ath_outw:
    mov     %edi, %edx
    mov     %esi, %eax
    out     %ax, %dx
    ret
    .globl ath_inl
ath_inl:
    mov     %edi, %edx
    in      %dx, %eax
    ret
    .globl ath_outl
ath_outl:
    mov     %edi, %edx
    mov     %esi, %eax
    out     %eax, %dx
    ret

// void ath_thread_leave(domain, stack, length): vm_unmap of the calling thread's own stack, then thread_exit, using no stack.
    .globl ath_thread_leave
ath_thread_leave:
    mov     $7, %eax
    syscall
1:  xor     %edi, %edi
    mov     $12, %eax
    syscall
    jmp     1b
