// Milestone 3 user programs: a client and a server in two domains, one endpoint (handle 0 in both).
// System calls (x8): 2 null+1us spin, 3 call(x0 handle, x1-x3 message) -> x0 status, x1-x3 reply,
// 4 reply_wait(x0 handle, x7 = 1 to skip the reply, x1-x3 reply) -> x0 status, x1-x3 request,
// 5 set_handoff(x0), 6 report(x0 buffer, x1 phases). Both programs are position independent and
// run at 0x80000000 in their own address space.
#define DATA     0x80100000
#define BATCHES  21
#define CALLS    50000
.section .rodata.user, "a", %progbits

.macro phase slot, mode, flag
    mov     x0, #\mode
    mov     x8, #5
    svc     #0
    mov     x26, #BATCHES
    add     x27, x22, #(\slot * 32 * 8)
.Lb\@:
    ldr     x19, =CALLS
    mrs     x20, cntvct_el0
.Lc\@:
    mov     x0, #0
    mov     x1, #\flag
    mov     x2, #1
    mov     x3, #2
    mov     x8, #3
    svc     #0
    sub     x19, x19, #1
    cbnz    x19, .Lc\@
    mrs     x21, cntvct_el0
    sub     x21, x21, x20
    str     x21, [x27], #8
    sub     x26, x26, #1
    cbnz    x26, .Lb\@
.endm

.globl client_blob_start
.globl client_blob_end
client_blob_start:
    ldr     x22, =DATA
    phase   0, 0, 0                          // queue (no direct handoff)
    phase   1, 1, 0                          // direct handoff
    phase   2, 0, 0                          // queue again: ABAB, so drift shows
    phase   3, 1, 0
    phase   4, 1, 1                          // handoff, the server spins 1 us: the control
    mov     x0, x22
    mov     x1, #5
    mov     x8, #6
    svc     #0
1:  b       1b
.ltorg
client_blob_end:

.globl server_blob_start
.globl server_blob_end
server_blob_start:
    mov     x7, #1                           // nothing to reply to yet
.Lloop:
    mov     x0, #0
    mov     x8, #4
    svc     #0
    cmp     x1, #1                           // x1 = 1: the control, spin 1 us before replying
    b.ne    .Lreply
    mov     x8, #2
    svc     #0
.Lreply:
    mov     x7, #0
    b       .Lloop
.ltorg
server_blob_end:

.text
.globl arch_client_blob_start
arch_client_blob_start:
    adrp    x0, client_blob_start
    add     x0, x0, :lo12:client_blob_start
    ret
.globl arch_client_blob_end
arch_client_blob_end:
    adrp    x0, client_blob_end
    add     x0, x0, :lo12:client_blob_end
    ret
.globl arch_server_blob_start
arch_server_blob_start:
    adrp    x0, server_blob_start
    add     x0, x0, :lo12:server_blob_start
    ret
.globl arch_server_blob_end
arch_server_blob_end:
    adrp    x0, server_blob_end
    add     x0, x0, :lo12:server_blob_end
    ret

// The idle thread (every core has one): ask the kernel to wait for work.
.section .rodata.user, "a", %progbits
.globl idle_blob_start
.globl idle_blob_end
idle_blob_start:
1:  mov     x8, #7
    svc     #0
    b       1b
idle_blob_end:

// S4's call-heavy client: wait for the start tick, call as fast as it can until the deadline,
// report how many calls it made. DATA: [0] start, [1] deadline, [2] calls, [3] end tick.
.globl load_client_start
.globl load_client_end
load_client_start:
    ldr     x22, =DATA
    ldr     x24, [x22, #0]
    ldr     x23, [x22, #8]
1:  mrs     x0, cntvct_el0
    cmp     x0, x24
    b.lo    1b
    mov     x25, #0
2:  mov     x19, #64
3:  mov     x0, #0
    mov     x1, #0
    mov     x2, #1
    mov     x3, #2
    mov     x8, #3
    svc     #0
    sub     x19, x19, #1
    cbnz    x19, 3b
    add     x25, x25, #64
    mrs     x0, cntvct_el0
    cmp     x0, x23
    b.lo    2b
    str     x25, [x22, #16]
    str     x0, [x22, #24]
    mov     x0, x22
    mov     x8, #6
    svc     #0
4:  mov     x8, #7
    svc     #0
    b       4b
.ltorg
load_client_end:

.text
.globl arch_idle_blob_start
arch_idle_blob_start:
    adrp    x0, idle_blob_start
    add     x0, x0, :lo12:idle_blob_start
    ret
.globl arch_idle_blob_end
arch_idle_blob_end:
    adrp    x0, idle_blob_end
    add     x0, x0, :lo12:idle_blob_end
    ret
.globl arch_load_client_start
arch_load_client_start:
    adrp    x0, load_client_start
    add     x0, x0, :lo12:load_client_start
    ret
.globl arch_load_client_end
arch_load_client_end:
    adrp    x0, load_client_end
    add     x0, x0, :lo12:load_client_end
    ret

// S4's memory client (fault-heavy, or mixed with calls). DATA: [0] start, [1] deadline, [2] pages
// touched, [3] end tick, [4] calls per touched page. Each round reads then writes 256 fresh pages
// (zero-fill faults; the read must see zero, also on a frame the kernel reused), then asks the
// kernel to drop them (svc 8). A non-zero read reports ~0.
.section .rodata.user, "a", %progbits
.globl fault_client_start
.globl fault_client_end
fault_client_start:
    ldr     x22, =DATA
    ldr     x24, [x22, #0]
    ldr     x23, [x22, #8]
    ldr     x26, [x22, #32]
    ldr     x27, =0xC0000000
1:  mrs     x0, cntvct_el0
    cmp     x0, x24
    b.lo    1b
    mov     x25, #0
2:  mov     x19, #0
    mov     x20, x27
3:  ldr     x5, [x20]
    cbnz    x5, 9f
    str     x19, [x20]
    mov     x21, x26
4:  cbz     x21, 5f
    mov     x0, #0
    mov     x1, #0
    mov     x2, #1
    mov     x3, #2
    mov     x8, #3
    svc     #0
    sub     x21, x21, #1
    b       4b
5:  add     x20, x20, #4096
    add     x19, x19, #1
    cmp     x19, #256
    b.lo    3b
    add     x25, x25, #256
    mov     x8, #8
    svc     #0
    mrs     x0, cntvct_el0
    cmp     x0, x23
    b.lo    2b
    b       10f
9:  mov     x25, #-1
10: str     x25, [x22, #16]
    str     x0, [x22, #24]
    mov     x0, x22
    mov     x8, #6
    svc     #0
11: mov     x8, #7
    svc     #0
    b       11b
.ltorg
fault_client_end:

.text
.globl arch_fault_client_start
arch_fault_client_start:
    adrp    x0, fault_client_start
    add     x0, x0, :lo12:fault_client_start
    ret
.globl arch_fault_client_end
arch_fault_client_end:
    adrp    x0, fault_client_end
    add     x0, x0, :lo12:fault_client_end
    ret

// Milestone 11: the S3 client for the SHORT-FRAME call ABI (spikes/s3-s4/PLAN.md). A call or reply clobbers every
// register except x0-x3, x7, sp, pc and the status: the kernel saves and loads only those. So this client keeps ALL its
// loop state in memory (DATA+0x800...) and reloads its base after every call: the user-side cost of that ABI is in the
// number. It checks every reply (x0 = 0, x2 = 1, x3 = 2) and counts mismatches at DATA+0x500, which the kernel prints.
#define V_COUNT 0x800
#define V_BATCH 0x808
#define V_START 0x810
#define V_PTR   0x818
#define V_ERR   0x500
.section .rodata.user, "a", %progbits
.macro sphase slot, mode, flag
    mov     x0, #\mode
    mov     x8, #5
    svc     #0
    ldr     x22, =DATA
    mov     x9, #BATCHES
    str     x9, [x22, #V_BATCH]
    add     x9, x22, #(\slot * 32 * 8)
    str     x9, [x22, #V_PTR]
.Lsb\@:
    ldr     x9, =CALLS
    str     x9, [x22, #V_COUNT]
    mrs     x9, cntvct_el0
    str     x9, [x22, #V_START]
.Lsc\@:
    mov     x0, #0
    mov     x1, #\flag
    mov     x2, #1
    mov     x3, #2
    mov     x8, #3
    svc     #0
    ldr     x22, =DATA                       // every register but x0-x3, x7 is gone
    cbnz    x0, .Lsbad\@
    cmp     x2, #1
    b.ne    .Lsbad\@
    cmp     x3, #2
    b.ne    .Lsbad\@
.Lsok\@:
    ldr     x19, [x22, #V_COUNT]
    sub     x19, x19, #1
    str     x19, [x22, #V_COUNT]
    cbnz    x19, .Lsc\@
    mrs     x21, cntvct_el0
    ldr     x20, [x22, #V_START]
    sub     x21, x21, x20
    ldr     x27, [x22, #V_PTR]
    str     x21, [x27], #8
    str     x27, [x22, #V_PTR]
    ldr     x26, [x22, #V_BATCH]
    sub     x26, x26, #1
    str     x26, [x22, #V_BATCH]
    cbnz    x26, .Lsb\@
    b       .Lsdone\@
.Lsbad\@:
    ldr     x9, [x22, #V_ERR]
    add     x9, x9, #1
    str     x9, [x22, #V_ERR]
    b       .Lsok\@
.Lsdone\@:
.endm
.globl client_short_blob_start
.globl client_short_blob_end
client_short_blob_start:
    ldr     x22, =DATA
    str     xzr, [x22, #V_ERR]
    sphase  0, 0, 0
    sphase  1, 1, 0
    sphase  2, 0, 0
    sphase  3, 1, 0
    sphase  4, 1, 1
    ldr     x22, =DATA
    mov     x0, x22
    mov     x1, #5
    mov     x8, #6
    svc     #0
1:  b       1b
.ltorg
client_short_blob_end:
.text
.globl arch_client_short_blob_start
arch_client_short_blob_start:
    adrp    x0, client_short_blob_start
    add     x0, x0, :lo12:client_short_blob_start
    ret
.globl arch_client_short_blob_end
arch_client_short_blob_end:
    adrp    x0, client_short_blob_end
    add     x0, x0, :lo12:client_short_blob_end
    ret

// S5's board leg (spikes/s5-clone/PLAN.md): a program that owns a 1 GiB window at 0xC0000000 (512 leaves of 512 pages).
// x26 = D (dense leaves, from DATA+32); word 0 of page p holds p+1 ("old"); a write stores p | 1<<40 ("new").
// svc 9 clone(x0 = mode), 10 verify(x0 = scenario), 11 mark(x0 = class), 13 destroy the clone, 6 report.
#define S5REPS 11
.section .rodata.user, "a", %progbits
.macro s5_scenario mode, id, mark
    bl      s5_populate
    mov     x0, #\mode
    mov     x8, #9
    svc     #0
.if \mark
    mov     x0, #1
    mov     x8, #11
    svc     #0
.endif
    mov     x1, #0
    mov     x3, #0
    mov     x2, x26
    bl      s5_write                         // page 0 of the dense leaves: a first write under a full shared leaf
.if \mark
    mov     x0, #2
    mov     x8, #11
    svc     #0
.endif
    mov     x1, #1
    mov     x3, #0
    mov     x2, x26
    bl      s5_write                         // page 1 of the dense leaves: a normal break (the leaf is private now)
.if \mark
    mov     x0, #3
    mov     x8, #11
    svc     #0
.endif
    mov     x1, #0
    mov     x3, x26
    mov     x2, #512
    bl      s5_write                         // page 0 of the sparse leaves: a first write under a one-child shared leaf
.if \mark
    mov     x0, #0
    mov     x8, #11
    svc     #0
.endif
    mov     x0, #\id
    mov     x8, #10
    svc     #0
    mov     x8, #13
    svc     #0
.endm
.globl s5_client_start
.globl s5_client_end
s5_client_start:
    ldr     x22, =DATA
    ldr     x26, [x22, #32]
    ldr     x27, =0xC0000000
    ldr     x28, =0x10000000000
    mov     x25, #S5REPS
1:  bl      s5_populate                      // write every populated page (maps the whole window again after each drop)
    mov     x0, #0
    mov     x8, #9
    svc     #0
    mov     x8, #13
    svc     #0
    subs    x25, x25, #1
    b.ne    1b
    s5_scenario 0, 0, 1                      // the proper clone, with the first-write samples
    s5_scenario 1, 1, 0                      // control A: no drop, no flush
    s5_scenario 2, 2, 0                      // control B: dropped, not flushed
    mov     x0, x22
    mov     x1, #5
    mov     x8, #6
    svc     #0
2:  b       2b
// x9 leaf, x10 address, x11 count, x13 page index, x14 value
s5_populate:
    mov     x9, #0
1:  lsl     x13, x9, #9
    lsl     x10, x13, #12
    add     x10, x10, x27
    mov     x11, #1
    cmp     x9, x26
    b.hs    2f
    mov     x11, #512
2:  add     x14, x13, #1
    str     x14, [x10]
    add     x10, x10, #4096
    add     x13, x13, #1
    subs    x11, x11, #1
    b.ne    2b
    add     x9, x9, #1
    cmp     x9, #512
    b.lo    1b
    ret
// x1 = page within the leaf, x3 = first leaf, x2 = end leaf (exclusive): write "new" to that page of each leaf
s5_write:
    mov     x9, x3
1:  cmp     x9, x2
    b.hs    2f
    lsl     x13, x9, #9
    add     x13, x13, x1
    lsl     x10, x13, #12
    add     x10, x10, x27
    orr     x14, x13, x28
    str     x14, [x10]
    add     x9, x9, #1
    b       1b
2:  ret
.ltorg
s5_client_end:
.text
.globl arch_s5_client_start
arch_s5_client_start:
    adrp    x0, s5_client_start
    add     x0, x0, :lo12:s5_client_start
    ret
.globl arch_s5_client_end
arch_s5_client_end:
    adrp    x0, s5_client_end
    add     x0, x0, :lo12:s5_client_end
    ret
