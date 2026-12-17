// [BM] The first user program (slices 10a and 8c): started by the kernel in a domain of its own, with its own Domain handle in x0.
// Written in assembly because it is the proof of the path (ELF in bootfs, a domain, threads, the calls) before the Swift floor exists;
// userboot proper replaces it. It logs a line, then proves the fault endpoint end to end: it binds an endpoint as its own domain's
// fault endpoint, starts a second thread that reads unmapped memory, takes the fault as a call (bit 63 set, address, kind), answers
// ResumeAt a recovery address, and then takes the ordinary call the thread makes there (bit 63 clear). Each step that fails ends the
// domain with its own number as the exit code; success ends it with 0. Every step waits on a call, so nothing here depends on timing.
    .text
    .globl _start
_start:
    mov     x19, x0                          // the domain handle
    adr     x0, msg
    mov     x1, #(msg_end - msg)
    mov     x8, #32                          // log_write
    svc     #0
    ldr     x9, =0x7fffffe000               // the support page: ABI version 1, a counter rate
    ldr     x10, [x9]
    cmp     x10, #1
    b.eq    20f
    mov     x9, #20
    b       die
20: ldr     x10, [x9, #16]
    cbnz    x10, 21f
    mov     x9, #21
    b       die
21: mov     x8, #20                          // endpoint_create -> handle
    svc     #0
    cbnz    x0, 1f
    mov     x20, x1
    b       2f
1:  mov     x9, #1
    b       die
2:  mov     x0, x19                          // fault_bind(self, endpoint)
    mov     x1, x20
    mov     x8, #30
    svc     #0
    cbz     x0, 3f
    mov     x9, #2
    b       die
3:  mov     x0, #0                           // sched_create(Fixed, priority 5, quantum 2, unlimited)
    mov     x1, #5
    mov     x2, #2
    mov     x3, #0
    mov     x4, #0
    mov     x8, #9
    svc     #0
    cbz     x0, 4f
    mov     x9, #3
    b       die
4:  mov     x21, x1
    mov     x0, x19                          // thread_create(self, sched, child, no stack, endpoint)
    mov     x1, x21
    adr     x2, child
    mov     x3, #0
    mov     x4, x20
    sub     x5, sp, #0x200                   // the thread pointer: a stack word the thread reads back
    ldr     x9, =0x7157
    str     x9, [x5]
    mov     x8, #10
    svc     #0
    cbz     x0, 5f
    mov     x9, #4
    b       die
5:  mov     x0, x1                           // thread_start
    mov     x8, #11
    svc     #0
    cbz     x0, 6f
    mov     x9, #5
    b       die
6:  mov     x23, sp
    sub     x23, x23, #0x100                 // the receive buffer, on the stack
    mov     x0, x20                          // ipc_recv: the fault
    mov     x1, x23
    mov     x2, #8
    mov     x8, #17
    svc     #0
    cbz     x0, 7f
    mov     x9, #6
    b       die
7:  mov     x24, x1                          // the reply token
    mov     x9, #8
    movk    x9, #0x8000, lsl #48
    cmp     x3, x9                           // 8 words, from the kernel
    b.eq    8f
    mov     x9, #7
    b       die
8:  ldr     x9, [x23, #8]                    // kind: 1, unmapped
    cmp     x9, #1
    b.eq    9f
    mov     x9, #8
    b       die
9:  mov     x10, #0x28
    lsl     x10, x10, #32                    // the address the thread read
    ldr     x9, [x23, #16]
    cmp     x9, x10
    b.eq    10f
    mov     x9, #9
    b       die
10: adr     x9, recover
    str     x9, [x23]
    mov     x0, x24                          // ipc_reply(token, buffer, 1 word, ResumeAt)
    mov     x1, x23
    mov     x2, #1
    mov     x3, #1
    mov     x8, #18
    svc     #0
    cbz     x0, 11f
    mov     x9, #10
    b       die
11: mov     x0, x20                          // ipc_recv: the thread's own call, from its recovery address
    mov     x1, x23
    mov     x2, #8
    mov     x8, #17
    svc     #0
    cbz     x0, 12f
    mov     x9, #11
    b       die
12: mov     x24, x1
    cbz     x3, 13f                          // no words, and bit 63 clear: a thread's call, not a fault
    mov     x9, #12
    b       die
13: cmp     x2, #0x55
    b.eq    14f
    mov     x9, #13
    b       die
14: mov     x0, x24                          // ipc_reply(token, buffer, 0 words, 0): lets the thread go
    mov     x1, x23
    mov     x2, #0
    mov     x3, #0
    mov     x8, #18
    svc     #0
    adr     x0, msg2
    mov     x1, #(msg2_end - msg2)
    mov     x8, #32
    svc     #0
    mov     x9, #0
die:
    mov     x1, x9
    mov     x0, x19                          // domain_kill(self, code)
    mov     x8, #29
    svc     #0
15: b       15b

// The second thread: reads memory nobody mapped. Its fault is answered with ResumeAt the label below, where it makes an ordinary call.
child:
    mov     x19, x0                          // the endpoint
    mrs     x9, tpidr_el0                    // thread_create's tls: the word it points at
    ldr     x9, [x9]
    ldr     x10, =0x7157
    mov     x22, #0x55
    mov     x11, #0x66
    cmp     x9, x10
    csel    x22, x22, x11, eq                // the tag of its call says whether it did
    mov     x2, #0x28
    lsl     x2, x2, #32
    ldr     x3, [x2]                         // faults
    mov     x0, #99                          // not reached when the fault is answered with ResumeAt
    mov     x8, #12
    svc     #0
    .balign 8
recover:
    mov     x0, x19                          // ipc_call(endpoint, a buffer (unread: 0 words), 0 words, tag 0x55, 0 reply words)
    adr     x1, recover
    mov     x2, #0
    mov     x3, x22
    mov     x4, #0
    mov     x5, #0
    mov     x8, #16
    svc     #0
    mov     x0, #0                           // thread_exit(0)
    mov     x8, #12
    svc     #0
16: b       16b
    .balign 8
msg:
    .ascii  "athanor: userboot runs in its own domain, loaded from bootfs\n"
msg_end:
msg2:
    .ascii  "athanor: userboot: a fault became a call and its thread resumed at the recovery address\n"
msg2_end:
