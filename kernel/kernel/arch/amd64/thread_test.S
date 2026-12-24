// The first threads, amd64: the same program as arm64's thread_test.S. The boot thread makes a scheduling context and a thread through
// the calls, starts it, and spins without ever yielding until the new thread has run, which only a timer preemption allows on one core.
// A second thread touches memory nothing maps; this thread answers its fault (a call on the endpoint bound to the domain) with
// KillThread, and it must end with the fault's code. Position independent; D, the data page, is the code page + 0x1000.
// A call: rax the number, rdi rsi rdx r10 r8 r9 the arguments; back in rax the status and rdi rsi rdx r8 the results.
.section .rodata.user, "a", @progbits
.globl thr_blob_start
.globl thr_blob_end
.macro chk reg, val
    inc     %r15
    xor     %r9d, %r9d
    cmp     $\val, \reg
    sete    %r9b
    add     %r9, %r14
.endm
thr_blob_start:
    lea     thr_blob_start(%rip), %rbx
    add     $0x1000, %rbx                    // D
    mov     %rdi, %r12                       // the domain handle
    xor     %r14d, %r14d
    xor     %r15d, %r15d
    mov     $9, %eax                         // sched_create(Fixed, priority 5, quantum 2, unlimited): ok
    xor     %edi, %edi
    mov     $5, %esi
    mov     $2, %edx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    syscall
    chk     %rax, 0
    mov     %rdi, %r13                       // the context's handle
    mov     $10, %eax                        // thread_create(domain, sched, child, no stack, arg 1): ok
    mov     %r12, %rdi
    mov     %r13, %rsi
    lea     child(%rip), %rdx
    xor     %r10d, %r10d
    mov     $1, %r8d
    syscall
    chk     %rax, 0
    mov     %rdi, %rbp                       // the thread's handle
    mov     $13, %eax                        // thread_info: created (0)
    mov     %rbp, %rdi
    syscall
    chk     %rdi, 0
    mov     $11, %eax                        // thread_start: ok; again: Invalid (3)
    mov     %rbp, %rdi
    syscall
    chk     %rax, 0
    mov     $11, %eax
    mov     %rbp, %rdi
    syscall
    chk     %rax, 3
1:  cmpq    $0, 8(%rbx)                      // never yields: the child runs only if the timer takes this thread off the core
    je      1b
2:  mov     $13, %eax                        // until the child has exited (state 4) ...
    mov     %rbp, %rdi
    syscall
    cmp     $4, %rdi
    jne     2b
    chk     %rsi, 0x55                       // ... with its exit code
    mov     $20, %eax                        // endpoint_create; fault_bind(self, endpoint): this thread answers the faults of the next
    syscall
    mov     %rdi, 0x40(%rbx)
    mov     %rdi, %rsi
    mov     $30, %eax
    mov     %r12, %rdi
    syscall
    mov     $10, %eax                        // a thread that touches nothing mapped
    mov     %r12, %rdi
    mov     %r13, %rsi
    lea     faulter(%rip), %rdx
    xor     %r10d, %r10d
    xor     %r8d, %r8d
    syscall
    mov     %rdi, %rbp
    mov     $11, %eax
    mov     %rbp, %rdi
    syscall
    mov     $17, %eax                        // ipc_recv: its fault, as a call
    mov     0x40(%rbx), %rdi
    lea     0x100(%rbx), %rsi
    mov     $8, %edx
    syscall
    mov     %rdi, %rdi                       // ipc_reply(token, buffer, no words, KillThread)
    mov     $18, %eax
    lea     0x100(%rbx), %rsi
    xor     %edx, %edx
    mov     $2, %r10d
    syscall
3:  mov     $13, %eax
    mov     %rbp, %rdi
    syscall
    cmp     $4, %rdi
    jne     3b
    shr     $48, %rsi
    inc     %r15
    xor     %r9d, %r9d
    cmp     $0xfa17, %rsi                    // its code says a fault ended it
    sete    %r9b
    add     %r9, %r14
    mov     $10, %eax                        // thread_create with a thread handle for the context: BadHandle (1)
    mov     %r12, %rdi
    mov     %rbp, %rsi
    lea     child(%rip), %rdx
    syscall
    chk     %rax, 1
    mov     $0xff, %eax                      // the test's report
    mov     %r14, %rdi
    mov     %r15, %rsi
    syscall
9:  jmp     9b
child:
    lea     thr_blob_start(%rip), %rbx
    add     $0x1000, %rbx
    movq    $1, 8(%rbx)
    mov     $12, %eax                        // thread_exit(0x55)
    mov     $0x55, %edi
    syscall
8:  jmp     8b
faulter:
    mov     $0x10, %eax
    mov     (%rax), %rax
7:  jmp     7b
thr_blob_end:

// Where it is, for the test: with it here, a kernel whose tests are off links none of this file.
.section .text
.globl arch_thr_blob_start
arch_thr_blob_start:
    lea     thr_blob_start(%rip), %rax
    ret
.globl arch_thr_blob_end
arch_thr_blob_end:
    lea     thr_blob_end(%rip), %rax
    ret
