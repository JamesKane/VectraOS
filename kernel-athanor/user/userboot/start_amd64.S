// [BM] The first user program on amd64: the same proof as start.S (arm64), in the amd64 call convention (number in eax; arguments rdi rsi
// rdx r10 r8 r9; back in rax the status and rdi rsi rdx r8 the results). It logs a line, then proves the fault endpoint end to end: it binds an
// endpoint as its own domain's fault endpoint, starts a second thread that reads unmapped memory, takes the fault as a call (bit 63 set,
// address, kind), answers ResumeAt a recovery address, and then takes the ordinary call the thread makes there (bit 63 clear). Each step
// that fails ends the domain with its own number as the exit code; success ends it with 0. Every step waits on a call, so nothing depends on timing.
    .text
    .globl _start
_start:
    mov     %rdi, %r12                       // the domain handle
    lea     msg(%rip), %rdi
    mov     $(msg_end - msg), %esi
    mov     $32, %eax                        // log_write
    syscall
    movabs  $0x7fffffe000, %rax            // the support page: ABI version 1, a counter rate
    mov     $20, %ebp
    cmpq    $1, (%rax)
    jne     die
    mov     $21, %ebp
    cmpq    $0, 16(%rax)
    je      die
    mov     $20, %eax                        // endpoint_create -> handle
    syscall
    mov     $1, %ebp
    test    %rax, %rax
    jnz     die
    mov     %rdi, %r13
    mov     $30, %eax                        // fault_bind(self, endpoint)
    mov     %r12, %rdi
    mov     %r13, %rsi
    syscall
    mov     $2, %ebp
    test    %rax, %rax
    jnz     die
    mov     $9, %eax                         // sched_create(Fixed, priority 5, quantum 2, unlimited)
    xor     %edi, %edi
    mov     $5, %esi
    mov     $2, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    syscall
    mov     $3, %ebp
    test    %rax, %rax
    jnz     die
    mov     %rdi, %r14
    mov     $10, %eax                        // thread_create(self, sched, child, no stack, endpoint)
    mov     %r12, %rdi
    mov     %r14, %rsi
    lea     child(%rip), %rdx
    xor     %r10d, %r10d
    mov     %r13, %r8
    lea     -0x200(%rsp), %r9                // the thread pointer: a stack word the thread reads back
    movq    $0x7157, (%r9)
    syscall
    mov     $4, %ebp
    test    %rax, %rax
    jnz     die
    mov     $11, %eax                        // thread_start
    syscall                                  // (rdi is the thread's handle, as thread_create returned it)
    mov     $5, %ebp
    test    %rax, %rax
    jnz     die
    lea     -0x100(%rsp), %r15               // the receive buffer, on the stack
    mov     $17, %eax                        // ipc_recv: the fault
    mov     %r13, %rdi
    mov     %r15, %rsi
    mov     $8, %edx
    syscall
    mov     $6, %ebp
    test    %rax, %rax
    jnz     die
    mov     %rdi, %rbx                       // the reply token
    movabs  $0x8000000000000008, %rax
    mov     $7, %ebp
    cmp     %rax, %rdx                       // 8 words, from the kernel
    jne     die
    mov     $8, %ebp
    cmpq    $1, 8(%r15)                      // kind: 1, unmapped
    jne     die
    movabs  $0x2800000000, %rax              // the address the thread read
    mov     $9, %ebp
    cmp     %rax, 16(%r15)
    jne     die
    lea     recover(%rip), %rax
    mov     %rax, (%r15)
    mov     $18, %eax                        // ipc_reply(token, buffer, 1 word, ResumeAt)
    mov     %rbx, %rdi
    mov     %r15, %rsi
    mov     $1, %edx
    mov     $1, %r10d
    syscall
    mov     $10, %ebp
    test    %rax, %rax
    jnz     die
    mov     $17, %eax                        // ipc_recv: the thread's own call, from its recovery address
    xor     %r10d, %r10d                     // no deadline (r10 still holds the reply's verdict: arm64's results clobber that register)
    mov     %r13, %rdi
    mov     %r15, %rsi
    mov     $8, %edx
    syscall
    mov     $11, %ebp
    test    %rax, %rax
    jnz     die
    mov     %rdi, %rbx
    mov     $12, %ebp
    test    %rdx, %rdx                       // no words, and bit 63 clear: a thread's call, not a fault
    jnz     die
    mov     $13, %ebp
    cmp     $0x55, %rsi
    jne     die
    mov     $18, %eax                        // ipc_reply(token, buffer, 0 words, 0): lets the thread go
    mov     %rbx, %rdi
    mov     %r15, %rsi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    lea     msg2(%rip), %rdi
    mov     $(msg2_end - msg2), %esi
    mov     $32, %eax
    syscall
    xor     %ebp, %ebp
die:
    mov     $29, %eax                        // domain_kill(self, code)
    mov     %r12, %rdi
    mov     %rbp, %rsi
    syscall
1:  jmp     1b

// The second thread: reads memory nobody mapped. Its fault is answered with ResumeAt the label below, where it makes an ordinary call.
child:
    mov     %rdi, %r12                       // the endpoint
    mov     %fs:0, %rax                      // thread_create's tls: the word it points at
    mov     $0x66, %r13d
    cmp     $0x7157, %rax
    jne     1f
    mov     $0x55, %r13d                     // the tag of its call says whether it did
1:
    movabs  $0x2800000000, %rax
    mov     (%rax), %rbx                     // faults
    mov     $12, %eax                        // not reached when the fault is answered with ResumeAt
    mov     $99, %edi
    syscall
    .balign 8
recover:
    mov     $16, %eax                        // ipc_call(endpoint, a buffer (unread: 0 words), 0 words, tag 0x55, 0 reply words)
    mov     %r12, %rdi
    lea     recover(%rip), %rsi
    xor     %edx, %edx
    mov     %r13, %r10
    xor     %r8d, %r8d
    xor     %r9d, %r9d
    syscall
    mov     $12, %eax                        // thread_exit(0)
    xor     %edi, %edi
    syscall
2:  jmp     2b
    .balign 8
msg:
    .ascii  "athanor: userboot runs in its own domain, loaded from bootfs\n"
msg_end:
msg2:
    .ascii  "athanor: userboot: a fault became a call and its thread resumed at the recovery address\n"
msg2_end:
