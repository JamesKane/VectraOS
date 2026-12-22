// The milestone-2 user program (EL0). Position independent; the kernel copies it to 0x2000000000.
// Phase A times `svc #0` (the kernel's null call); phase B times `svc #2` (the same, plus a spin of
// 24 counter ticks = 1 us at 24 MHz: the positive control). Each phase: BATCHES batches of CALLS
// calls, one counter delta per batch stored at DATA (phase B 32 words on). Then `svc #1` reports.
#define DATA     0x2000100000
#define BATCHES  21
#define CALLS    100000
.section .rodata.user, "a", %progbits
.globl user_blob_start
.globl user_blob_end
.macro phase offset, num
    mov     x26, #BATCHES
    add     x27, x22, #(\offset * 8)
.Lb\@:
    ldr     x19, =CALLS
    mrs     x20, cntvct_el0
.Lc\@:
    mov     x8, #\num
    svc     #0
    sub     x19, x19, #1
    cbnz    x19, .Lc\@
    mrs     x21, cntvct_el0
    sub     x21, x21, x20
    str     x21, [x27], #8
    sub     x26, x26, #1
    cbnz    x26, .Lb\@
.endm
user_blob_start:
    ldr     x22, =DATA
    phase   0, 0                             // A: the null call
    phase   32, 2                            // B: the control
    mov     x0, x22
    mov     x1, #BATCHES
    mov     x8, #1
    svc     #0
1:  b       1b
.ltorg
user_blob_end:
