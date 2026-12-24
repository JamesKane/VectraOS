// Slice 5d's EL0 programs, for several cores: the boot thread makes eight workers (a context, then thread_create and thread_start eight
// times), each of which adds to one shared word with an atomic add 400000 times and counts itself done; the boot thread (which never
// yields) waits for the count, checks the sum is exact, and reports. Position independent; D, the data page, is the code page + 0x1000.
.arch_extension lse
.section .rodata.user, "a", %progbits
.globl mc_blob_start
.globl mc_blob_end
mc_blob_start:
    adr     x20, mc_blob_start
    add     x20, x20, #0x1000
    mov     x19, x0                          // the domain handle
    mov     x23, #0                          // checks passed
    mov     x25, #0                          // every status of the eight creates and starts, ORed
    mov     x8, #9                           // sched_create(Fixed, priority 5, quantum 2, unlimited)
    mov     x0, #0
    mov     x1, #5
    mov     x2, #2
    mov     x3, #0
    mov     x4, #0
    svc     #0
    orr     x25, x25, x0
    mov     x21, x1
    mov     x26, #0                          // the worker's index
1:  adr     x2, worker                       // thread_create(domain, sched, worker, no stack, index)
    mov     x8, #10
    mov     x0, x19
    mov     x1, x21
    mov     x3, #0
    mov     x4, x26
    svc     #0
    orr     x25, x25, x0
    mov     x8, #11                          // thread_start(handle)
    mov     x0, x1
    svc     #0
    orr     x25, x25, x0
    add     x26, x26, #1
    cmp     x26, #8
    b.ne    1b
    cmp     x25, #0                          // check 1: every call said ok
    cset    x9, eq
    add     x23, x23, x9
2:  ldr     x9, [x20, #0x18]                 // never yields: waits for the eight to count themselves done
    cmp     x9, #8
    b.ne    2b
    ldr     x9, [x20, #0x10]
    mov     x10, #0xd400
    movk    x10, #0x30, lsl #16              // 8 * 400000
    cmp     x9, x10                          // check 2: the atomic sum is exact
    cset    x9, eq
    add     x23, x23, x9
    add     x23, x23, #1                     // check 3: the count reached 8 (the loop above)
    mov     x25, #0                          // the ping-pong: a thread that takes the turns the boot thread gives it, 500 times, through addr_wait and addr_wake
    adr     x2, pong
    mov     x8, #10
    mov     x0, x19
    mov     x1, x21
    mov     x3, #0
    mov     x4, #0
    svc     #0
    orr     x25, x25, x0
    mov     x28, x1                          // its handle
    mov     x8, #11
    mov     x0, x1
    svc     #0
    orr     x25, x25, x0
    cmp     x25, #0                          // check 4: it was made and started
    cset    x9, eq
    add     x23, x23, x9
    mov     x27, #500
4:  mov     x9, #1
    str     w9, [x20, #0x20]                 // turn = 1: the other thread's move
    mov     x8, #15                          // addr_wake(&turn, 1)
    add     x0, x20, #0x20
    mov     x1, #1
    svc     #0
5:  ldr     w9, [x20, #0x20]
    cbz     w9, 6f                           // it gave the turn back
    mov     x8, #14                          // addr_wait(&turn, 1)
    add     x0, x20, #0x20
    mov     x1, #1
    mov     x2, #0
    mov     x3, #0
    svc     #0
    b       5b
6:  subs    x27, x27, #1
    b.ne    4b
10: mov     x8, #13                          // it exits after its last turn: wait for that, so the kernel sees it
    mov     x0, x28
    svc     #0
    cmp     x1, #4
    b.ne    10b
    ldr     x9, [x20, #0x28]
    cmp     x9, #500                         // check 5: it took exactly 500 turns
    cset    x9, eq
    add     x23, x23, x9
    mov     x8, #20                          // endpoint_create
    svc     #0
    mov     x25, x0
    mov     x26, x1                          // the endpoint
    mov     x8, #21                          // badge_mint(endpoint, 0x77)
    mov     x0, x26
    mov     x1, #0x77
    svc     #0
    orr     x25, x25, x0
    mov     x28, x1                          // the badge: the client's handle
    adr     x2, srv                          // a server thread, given the endpoint as its argument
    mov     x8, #10
    mov     x0, x19
    mov     x1, x21
    mov     x3, #0
    mov     x4, x26
    svc     #0
    orr     x25, x25, x0
    mov     x29, x1
    mov     x8, #11
    mov     x0, x1
    svc     #0
    orr     x25, x25, x0
    mov     x27, #1                          // 200 calls: tag i, words {i, 3i}; the reply must be tag i+0x100, words {i+1, 3i+1}
11: add     x9, x27, x27, lsl #1
    stp     x27, x9, [x20, #0x100]
    mov     x8, #16                          // ipc_call(badge, buffer, 2 words, tag i, up to 2 words back)
    mov     x0, x28
    add     x1, x20, #0x100
    mov     x2, #2
    mov     x3, x27
    mov     x4, #2
    svc     #0
    orr     x25, x25, x0                     // status
    add     x9, x27, #0x100
    eor     x9, x9, x1                       // reply tag
    orr     x25, x25, x9
    eor     x9, x2, #2                       // reply words
    orr     x25, x25, x9
    ldp     x9, x10, [x20, #0x100]
    add     x11, x27, #1
    eor     x9, x9, x11
    orr     x25, x25, x9
    add     x11, x27, x27, lsl #1
    add     x11, x11, #1
    eor     x10, x10, x11
    orr     x25, x25, x10
    add     x27, x27, #1
    cmp     x27, #201
    b.ne    11b
    mov     x8, #16                          // the shutdown call: tag 0xffff
    mov     x0, x28
    add     x1, x20, #0x100
    mov     x2, #2
    mov     x3, #0xffff
    mov     x4, #2
    svc     #0
    orr     x25, x25, x0
12: mov     x8, #13                          // the server exits after it
    mov     x0, x29
    svc     #0
    cmp     x1, #4
    b.ne    12b
    cmp     x25, #0                          // check 6: every call, tag, length and word was right
    cset    x9, eq
    add     x23, x23, x9
    ldr     x9, [x20, #0x38]
    cmp     x9, #0                           // check 7: the server saw the badge 0x77 on every call
    cset    x9, eq
    add     x23, x23, x9
    mov     x8, #22                          // signal_create
    svc     #0
    mov     x26, x1
    mrs     x9, cntvct_el0                   // check 8: a signal_wait with a deadline 3 ms ahead ends with TimedOut, and not before it
    mrs     x10, cntfrq_el0
    movz    x11, #0xca00
    movk    x11, #0x3b9a, lsl #16            // 10^9
    udiv    x12, x9, x10                     // now, in nanoseconds: whole seconds first, the remainder times 10^9 fits 64 bits (the counter times 10^9 wraps after 295 s)
    msub    x14, x12, x10, x9
    mul     x12, x12, x11
    mul     x14, x14, x11
    udiv    x14, x14, x10
    add     x12, x12, x14
    movz    x13, #0xc6c0
    movk    x13, #0x2d, lsl #16              // 3 ms = 3000000 = 0x2dc6c0
    add     x12, x12, x13                    // the deadline
    mov     x8, #24
    mov     x0, x26
    mov     x1, #1
    mov     x2, x12
    svc     #0
    mov     x25, x0
    mrs     x9, cntvct_el0
    udiv    x15, x9, x10                     // after the wait, in nanoseconds, the same way
    msub    x14, x15, x10, x9
    mul     x15, x15, x11
    mul     x14, x14, x11
    udiv    x14, x14, x10
    add     x9, x15, x14
    cmp     x25, #0x15
    cset    x13, eq
    cmp     x9, x12
    cset    x14, hs
    and     x13, x13, x14
    add     x23, x23, x13
    mov     x8, #0xff
    mov     x0, x23
    mov     x1, #8
    svc     #0
9:  b       9b
pong:
    adr     x20, mc_blob_start
    add     x20, x20, #0x1000
    mov     x27, #500
7:  ldr     w9, [x20, #0x20]
    cmp     w9, #1
    b.eq    8f
    mov     x8, #14                          // addr_wait(&turn, 0): sleeps while it is not this thread's turn
    add     x0, x20, #0x20
    mov     x1, #0
    mov     x2, #0
    mov     x3, #0
    svc     #0
    b       7b
8:  ldr     x9, [x20, #0x28]
    add     x9, x9, #1
    str     x9, [x20, #0x28]                 // one turn taken
    str     wzr, [x20, #0x20]                // turn = 0
    mov     x8, #15                          // addr_wake(&turn, 1)
    add     x0, x20, #0x20
    mov     x1, #1
    svc     #0
    subs    x27, x27, #1
    b.ne    7b
    mov     x0, #0
    mov     x8, #12
    svc     #0
9:  b       9b
srv:
    adr     x20, mc_blob_start
    add     x20, x20, #0x1000
    add     x21, x20, #0x300                 // this thread's receive buffer
    mov     x19, x0                          // the endpoint
    mov     x8, #17                          // ipc_recv(endpoint, buffer, 32 words): token x1, tag x2, words x3, badge x4
    mov     x0, x19
    mov     x1, x21
    mov     x2, #32
    svc     #0
13: mov     x22, x1
    mov     x24, x2
    cmp     x4, #0x77
    b.eq    14f
    mov     x9, #1
    add     x10, x20, #0x38
    ldaddal x9, x11, [x10]                   // a call that did not carry the badge
14: ldp     x9, x10, [x21]
    add     x9, x9, #1
    add     x10, x10, #1
    stp     x9, x10, [x21]
    mov     x10, #0xffff
    cmp     x24, x10
    b.eq    15f
    mov     x8, #19                          // ipc_reply_recv(endpoint, token, buffer, 2, tag+0x100, buffer)
    mov     x0, x19
    mov     x1, x22
    mov     x2, x21
    mov     x3, #2
    add     x4, x24, #0x100
    mov     x5, x21
    svc     #0
    cbz     x0, 13b
    b       16f
15: mov     x8, #18                          // the last: ipc_reply, then out
    mov     x0, x22
    mov     x1, x21
    mov     x2, #2
    add     x3, x24, #0x100
    svc     #0
16: mov     x0, #0
    mov     x8, #12
    svc     #0
17: b       17b
worker:
    adr     x20, mc_blob_start
    add     x20, x20, #0x1000
    add     x3, x20, #0x10
    mov     x1, #1
    mov     x9, #0x1a80
    movk    x9, #0x6, lsl #16                // 400000
3:  ldaddal x1, x2, [x3]
    subs    x9, x9, #1
    b.ne    3b
    add     x3, x20, #0x18
    ldaddal x1, x2, [x3]                     // counted done
    mov     x0, #0
    mov     x8, #12                          // thread_exit(0)
    svc     #0
8:  b       8b
.ltorg
mc_blob_end:

// Where it is, for the test: with it here, a kernel whose tests are off links none of this file.
.section .text
.globl arch_mc_blob_start
arch_mc_blob_start:
    adrp    x0, mc_blob_start
    add     x0, x0, :lo12:mc_blob_start
    ret
.globl arch_mc_blob_end
arch_mc_blob_end:
    adrp    x0, mc_blob_end
    add     x0, x0, :lo12:mc_blob_end
    ret
