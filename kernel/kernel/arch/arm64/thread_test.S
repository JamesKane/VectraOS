// Slice 5c's EL0 programs: the boot thread makes a scheduling context and a thread through the calls, starts it, and spins without ever
// yielding until the new thread has run, which only a timer preemption allows on one core. A second thread touches memory nothing
// maps; this thread answers its fault (a call on the endpoint bound to the domain) with KillThread, and it must end with the fault's code. Position independent; D, the data page, is the code page + 0x1000.
.section .rodata.user, "a", %progbits
.globl thr_blob_start
.globl thr_blob_end
.macro chk reg, val
    add     x24, x24, #1
    cmp     \reg, #\val
    cset    x9, eq
    add     x23, x23, x9
.endm
thr_blob_start:
    adr     x20, thr_blob_start
    add     x20, x20, #0x1000
    mov     x19, x0                          // the domain handle
    mov     x23, #0
    mov     x24, #0
    mov     x8, #9                           // sched_create(Fixed, priority 5, quantum 2, unlimited): ok
    mov     x0, #0
    mov     x1, #5
    mov     x2, #2
    mov     x3, #0
    mov     x4, #0
    svc     #0
    chk     x0, 0
    mov     x21, x1                          // the context's handle
    adr     x2, child                        // thread_create(domain, sched, child, no stack, arg 1): ok
    mov     x8, #10
    mov     x0, x19
    mov     x1, x21
    mov     x3, #0
    mov     x4, #1
    svc     #0
    chk     x0, 0
    mov     x22, x1                          // the thread's handle
    mov     x8, #13                          // thread_info: created (0)
    mov     x0, x22
    svc     #0
    chk     x1, 0
    mov     x8, #11                          // thread_start: ok; again: Invalid (3)
    mov     x0, x22
    svc     #0
    chk     x0, 0
    mov     x8, #11
    mov     x0, x22
    svc     #0
    chk     x0, 3
1:  ldr     x9, [x20, #8]                    // never yields: the child runs only if the timer takes this thread off the core
    cbz     x9, 1b
2:  mov     x8, #13                          // until the child has exited (state 4) ...
    mov     x0, x22
    svc     #0
    cmp     x1, #4
    b.ne    2b
    chk     x2, 0x55                         // ... with its exit code
    mov     x8, #20                          // endpoint_create; fault_bind(self, endpoint): this thread answers the faults of the next
    svc     #0
    mov     x25, x1
    mov     x8, #30
    mov     x0, x19
    mov     x1, x25
    svc     #0
    adr     x2, faulter                      // a thread that touches nothing mapped
    mov     x8, #10
    mov     x0, x19
    mov     x1, x21
    mov     x3, #0
    mov     x4, #0
    svc     #0
    mov     x22, x1
    mov     x8, #11
    mov     x0, x22
    svc     #0
    mov     x8, #17                          // ipc_recv: its fault, as a call
    mov     x0, x25
    add     x1, x20, #0x100
    mov     x2, #8
    svc     #0
    mov     x8, #18                          // ipc_reply(token, buffer, no words, KillThread)
    mov     x0, x1
    add     x1, x20, #0x100
    mov     x2, #0
    mov     x3, #2
    svc     #0
3:  mov     x8, #13
    mov     x0, x22
    svc     #0
    cmp     x1, #4
    b.ne    3b
    lsr     x2, x2, #48
    mov     x10, #0xfa17
    add     x24, x24, #1
    cmp     x2, x10                          // its code says a fault ended it
    cset    x9, eq
    add     x23, x23, x9
    mov     x8, #10                          // thread_create with a thread handle for the context: BadHandle (1)
    mov     x0, x19
    mov     x1, x22
    adr     x2, child
    svc     #0
    chk     x0, 1
    mov     x8, #0xff                        // the test's report
    mov     x0, x23
    mov     x1, x24
    svc     #0
9:  b       9b
child:
    adr     x20, thr_blob_start
    add     x20, x20, #0x1000
    mov     x9, #1
    str     x9, [x20, #8]
    mov     x0, #0x55
    mov     x8, #12                          // thread_exit(0x55)
    svc     #0
8:  b       8b
faulter:
    mov     x9, #0x10
    ldr     x9, [x9]
7:  b       7b
.ltorg
thr_blob_end:

// Where it is, for the test: with it here, a kernel whose tests are off links none of this file.
.section .text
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
