// The multi-core test's ring-3 programs, amd64: the same as arm64's thread_mc.S. The boot thread makes eight workers, each of which adds to one
// shared word with an atomic increment 400000 times and counts itself done; the boot thread (which never yields) waits for the count, checks
// the sum is exact, and goes on to a ping-pong with a second thread through addr_wait and addr_wake, 200 calls to a server through a badge,
// and a signal_wait whose deadline passes. Position independent; D, the data page, is the code page + 0x1000. `mc_hz` is the TSC's rate, which
// the kernel writes into the code page before it starts (the program turns the TSC into nanoseconds to set a deadline).
// A call: rax the number, rdi rsi rdx r10 r8 r9 the arguments; back in rax the status and rdi rsi rdx r8 the results. A call's fifth argument
// (r9) can be a deadline, so it is zeroed before every call that has one: the checks below use r9 as a scratch.
.section .rodata.user, "a", @progbits
.globl mc_blob_start
.globl mc_blob_end
.macro check cc
    set\cc  %r9b
    movzbl  %r9b, %r9d
    add     %r9, %r14
    xor     %r9d, %r9d
.endm
mc_blob_start:
    lea     mc_blob_start(%rip), %rbx
    add     $0x1000, %rbx                    // D
    mov     %rdi, %r12                       // the domain handle
    xor     %r14d, %r14d                     // checks passed
    xor     %r15d, %r15d                     // every status of the creates and starts, ORed
    xor     %r9d, %r9d
    mov     $9, %eax                         // sched_create(Fixed, priority 5, quantum 2, unlimited)
    xor     %edi, %edi
    mov     $5, %esi
    mov     $2, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    syscall
    or      %rax, %r15
    mov     %rdi, %r13                       // the context's handle
    xor     %ebp, %ebp                       // the worker's index
1:  mov     $10, %eax                        // thread_create(domain, sched, worker, no stack, index)
    mov     %r12, %rdi
    mov     %r13, %rsi
    lea     worker(%rip), %rdx
    xor     %r10d, %r10d
    mov     %rbp, %r8
    syscall
    or      %rax, %r15
    mov     $11, %eax                        // thread_start(handle): the handle is the create's first result, still in rdi
    syscall
    or      %rax, %r15
    inc     %rbp
    cmp     $8, %rbp
    jne     1b
    test    %r15, %r15                       // check 1: every call said ok
    check   e
2:  cmpq    $8, 0x18(%rbx)                   // never yields: waits for the eight to count themselves done
    jne     2b
    cmpq    $3200000, 0x10(%rbx)             // check 2: the atomic sum is exact (8 * 400000)
    check   e
    inc     %r14                             // check 3: the count reached 8 (the loop above)
    xor     %r15d, %r15d                     // the ping-pong: a thread that takes the turns the boot thread gives it, 500 times
    mov     $10, %eax
    mov     %r12, %rdi
    mov     %r13, %rsi
    lea     pong(%rip), %rdx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    syscall
    or      %rax, %r15
    mov     %rdi, %rbp                       // its handle
    mov     $11, %eax
    syscall
    or      %rax, %r15
    test    %r15, %r15                       // check 4: it was made and started
    check   e
    movq    $500, 0x58(%rbx)
4:  movl    $1, 0x20(%rbx)                   // turn = 1: the other thread's move
    mov     $15, %eax                        // addr_wake(&turn, 1)
    lea     0x20(%rbx), %rdi
    mov     $1, %esi
    syscall
5:  cmpl    $0, 0x20(%rbx)
    je      6f                               // it gave the turn back
    mov     $14, %eax                        // addr_wait(&turn, 1)
    lea     0x20(%rbx), %rdi
    mov     $1, %esi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    jmp     5b
6:  decq    0x58(%rbx)
    jne     4b
10: mov     $13, %eax                        // it exits after its last turn: wait for that, so the kernel sees it
    mov     %rbp, %rdi
    syscall
    cmp     $4, %rdi
    jne     10b
    cmpq    $500, 0x28(%rbx)                 // check 5: it took exactly 500 turns
    check   e
    xor     %r15d, %r15d
    mov     $20, %eax                        // endpoint_create
    syscall
    or      %rax, %r15
    mov     %rdi, 0x60(%rbx)                 // the endpoint
    mov     $21, %eax                        // badge_mint(endpoint, 0x77)
    mov     $0x77, %esi
    syscall
    or      %rax, %r15
    mov     %rdi, 0x68(%rbx)                 // the badge: the client's handle
    mov     $10, %eax                        // a server thread, given the endpoint as its argument
    mov     %r12, %rdi
    mov     %r13, %rsi
    lea     srv(%rip), %rdx
    xor     %r10d, %r10d
    mov     0x60(%rbx), %r8
    syscall
    or      %rax, %r15
    mov     %rdi, 0x70(%rbx)
    mov     $11, %eax
    syscall
    or      %rax, %r15
    movq    $1, 0x78(%rbx)                   // 200 calls: tag i, words {i, 3i}; the reply must be tag i+0x100, words {i+1, 3i+1}
11: mov     0x78(%rbx), %rax
    lea     (%rax,%rax,2), %rcx
    mov     %rax, 0x100(%rbx)
    mov     %rcx, 0x108(%rbx)
    mov     $16, %eax                        // ipc_call(badge, buffer, 2 words, tag i, up to 2 words back, no deadline)
    mov     0x68(%rbx), %rdi
    lea     0x100(%rbx), %rsi
    mov     $2, %edx
    mov     0x78(%rbx), %r10
    mov     $2, %r8d
    xor     %r9d, %r9d
    syscall
    or      %rax, %r15                       // status
    mov     0x78(%rbx), %rcx
    add     $0x100, %rcx
    xor     %rdi, %rcx                       // reply tag
    or      %rcx, %r15
    xor     $2, %rsi                         // reply words
    or      %rsi, %r15
    mov     0x78(%rbx), %rcx
    inc     %rcx
    xor     0x100(%rbx), %rcx                // first word i+1
    or      %rcx, %r15
    mov     0x78(%rbx), %rcx
    lea     1(%rcx,%rcx,2), %rcx
    xor     0x108(%rbx), %rcx                // second word 3i+1
    or      %rcx, %r15
    incq    0x78(%rbx)
    cmpq    $201, 0x78(%rbx)
    jne     11b
    mov     $16, %eax                        // the shutdown call: tag 0xffff
    mov     0x68(%rbx), %rdi
    lea     0x100(%rbx), %rsi
    mov     $2, %edx
    mov     $0xffff, %r10d
    mov     $2, %r8d
    xor     %r9d, %r9d
    syscall
    or      %rax, %r15
12: mov     $13, %eax                        // the server exits after it
    mov     0x70(%rbx), %rdi
    syscall
    cmp     $4, %rdi
    jne     12b
    test    %r15, %r15                       // check 6: every call, tag, length and word was right
    check   e
    cmpq    $0, 0x38(%rbx)                   // check 7: the server saw the badge 0x77 on every call
    check   e
    mov     $22, %eax                        // signal_create
    syscall
    mov     %rdi, 0x80(%rbx)
    rdtsc                                    // check 8: a signal_wait with a deadline 3 ms ahead ends with TimedOut, and not before it
    shl     $32, %rdx
    or      %rdx, %rax
    mov     $1000000000, %rcx
    mul     %rcx
    mov     mc_hz(%rip), %rcx
    div     %rcx                             // now, in nanoseconds
    add     $3000000, %rax
    mov     %rax, %r13                       // the deadline
    mov     $24, %eax
    mov     0x80(%rbx), %rdi
    mov     $1, %esi
    mov     %r13, %rdx
    syscall
    mov     %rax, %r15
    rdtsc
    shl     $32, %rdx
    or      %rdx, %rax
    mov     $1000000000, %rcx
    mul     %rcx
    mov     mc_hz(%rip), %rcx
    div     %rcx                             // after the wait, in nanoseconds
    xor     %r9d, %r9d
    xor     %r10d, %r10d
    cmp     $0x15, %r15
    sete    %r9b
    cmp     %r13, %rax
    setae   %r10b
    and     %r10, %r9
    add     %r9, %r14
    mov     $0xff, %eax
    mov     %r14, %rdi
    mov     $8, %esi
    syscall
9:  jmp     9b
pong:
    lea     mc_blob_start(%rip), %rbx
    add     $0x1000, %rbx
    mov     $500, %r12d
7:  cmpl    $1, 0x20(%rbx)
    je      8f
    mov     $14, %eax                        // addr_wait(&turn, 0): sleeps while it is not this thread's turn
    lea     0x20(%rbx), %rdi
    xor     %esi, %esi
    xor     %edx, %edx
    xor     %r10d, %r10d
    syscall
    jmp     7b
8:  incq    0x28(%rbx)                       // one turn taken
    movl    $0, 0x20(%rbx)                   // turn = 0
    mov     $15, %eax                        // addr_wake(&turn, 1)
    lea     0x20(%rbx), %rdi
    mov     $1, %esi
    syscall
    dec     %r12d
    jne     7b
    mov     $12, %eax
    xor     %edi, %edi
    syscall
9:  jmp     9b
srv:
    lea     mc_blob_start(%rip), %rbx
    add     $0x1000, %rbx
    lea     0x300(%rbx), %r13                // this thread's receive buffer
    mov     %rdi, %r12                       // the endpoint
    mov     $17, %eax                        // ipc_recv(endpoint, buffer, 32 words): token rdi, tag rsi, words rdx, badge r8
    mov     %r12, %rdi
    mov     %r13, %rsi
    mov     $32, %edx
    xor     %r10d, %r10d
    syscall
13: mov     %rdi, %r14
    mov     %rsi, %r15
    cmp     $0x77, %r8
    je      14f
    lock incq 0x38(%rbx)                     // a call that did not carry the badge
14: incq    (%r13)
    incq    8(%r13)
    cmp     $0xffff, %r15
    je      15f
    mov     $19, %eax                        // ipc_reply_recv(endpoint, token, buffer, 2, tag+0x100, buffer)
    mov     %r12, %rdi
    mov     %r14, %rsi
    mov     %r13, %rdx
    mov     $2, %r10d
    lea     0x100(%r15), %r8
    mov     %r13, %r9
    syscall
    test    %rax, %rax
    jz      13b
    jmp     16f
15: mov     $18, %eax                        // the last: ipc_reply, then out
    mov     %r14, %rdi
    mov     %r13, %rsi
    mov     $2, %edx
    lea     0x100(%r15), %r10
    syscall
16: mov     $12, %eax
    xor     %edi, %edi
    syscall
17: jmp     17b
worker:
    lea     mc_blob_start(%rip), %rbx
    add     $0x1000, %rbx
    mov     $400000, %ecx
3:  lock incq 0x10(%rbx)
    dec     %ecx
    jne     3b
    lock incq 0x18(%rbx)                     // counted done
    mov     $12, %eax                        // thread_exit(0)
    xor     %edi, %edi
    syscall
8:  jmp     8b
.balign 8
mc_hz:
    .quad   0
mc_blob_end:
.section .text
.globl arch_mc_blob_start
arch_mc_blob_start:
    lea     mc_blob_start(%rip), %rax
    ret
.globl arch_mc_blob_end
arch_mc_blob_end:
    lea     mc_blob_end(%rip), %rax
    ret
.globl arch_mc_hz_offset
arch_mc_hz_offset:
    lea     mc_hz(%rip), %rax
    lea     mc_blob_start(%rip), %rdx
    sub     %rdx, %rax
    ret
