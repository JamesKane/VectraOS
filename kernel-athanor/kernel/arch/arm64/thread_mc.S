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
    mov     x8, #0xff
    mov     x0, x23
    mov     x1, #5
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
