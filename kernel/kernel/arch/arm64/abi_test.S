// The ABI's first user: an EL0 program (position independent, copied to 0x2000000000) that calls the four cap_* calls through svc
// with the numbers of include/athanor/abi.h, and checks what comes back. x0 is the status and x1..x3 the results. It finds its
// two handles at DATA (a live endpoint capability with GRANT and INSPECT, and one whose object was destroyed), counts the checks
// that hold in x20 and all of them in x21, and reports with call 0xff, which exists only for this test.
#define DATA 0x2000100000
.section .rodata.user, "a", %progbits
.globl abi_blob_start
.globl abi_blob_end
.macro chk reg, val
    add     x21, x21, #1
    cmp     \reg, #\val
    cset    x9, eq
    add     x20, x20, x9
.endm
abi_blob_start:
    ldr     x22, =DATA
    ldr     x23, [x22, #0]                   // the live capability
    ldr     x24, [x22, #8]                   // the one whose object is gone
    mov     x20, #0
    mov     x21, #0
    mov     x8, #4                           // cap_info(live): ok, kind Endpoint (5), rights GRANT|INSPECT (5)
    mov     x0, x23
    svc     #0
    mov     x10, x1
    mov     x11, x2
    chk     x0, 0
    chk     x10, 5
    chk     x11, 5
    mov     x8, #4                           // cap_info(null): BadHandle
    mov     x0, #0
    svc     #0
    chk     x0, 1
    mov     x8, #3                           // cap_copy(dead object's capability): Revoked
    mov     x0, x24
    mov     x1, #1
    svc     #0
    chk     x0, 0x0e
    mov     x8, #2                           // cap_attenuate(live, GRANT): ok, and the rights are now 1
    mov     x0, x23
    mov     x1, #1
    svc     #0
    chk     x0, 0
    mov     x8, #4
    mov     x0, x23
    svc     #0
    mov     x10, x2
    chk     x0, 0
    chk     x10, 1
    mov     x8, #2                           // cap_attenuate(live, INSPECT): NoRights, rights only shrink
    mov     x0, x23
    mov     x1, #4
    svc     #0
    chk     x0, 2
    mov     x8, #2                           // cap_attenuate(live, a right no kind has): Invalid
    mov     x0, x23
    mov     x1, #0x100000
    svc     #0
    chk     x0, 3
    mov     x8, #3                           // cap_copy(live, GRANT): ok, a new handle
    mov     x0, x23
    mov     x1, #1
    svc     #0
    mov     x25, x1
    chk     x0, 0
    add     x21, x21, #1                     // the new handle is not null and not the old one
    cmp     x25, #0
    cset    x9, ne
    cmp     x25, x23
    cset    x12, ne
    and     x9, x9, x12
    add     x20, x20, x9
    mov     x8, #1                           // cap_close(new): ok; again: Revoked; cap_info(new): Revoked
    mov     x0, x25
    svc     #0
    chk     x0, 0
    mov     x8, #1
    mov     x0, x25
    svc     #0
    chk     x0, 0x0e
    mov     x8, #4
    mov     x0, x25
    svc     #0
    chk     x0, 0x0e
    mov     x8, #99                          // a number that is not a call: Unsupported
    svc     #0
    chk     x0, 6
    mov     x8, #0                           // 0 is never a call
    svc     #0
    chk     x0, 6
    mov     x8, #0xff                        // report
    mov     x0, x20
    mov     x1, x21
    svc     #0
1:  b       1b
.ltorg
abi_blob_end:

// Where it is, for the test: with it here, a kernel whose tests are off links none of this file.
.section .text
.globl arch_abi_blob_start
arch_abi_blob_start:
    adrp    x0, abi_blob_start
    add     x0, x0, :lo12:abi_blob_start
    ret
.globl arch_abi_blob_end
arch_abi_blob_end:
    adrp    x0, abi_blob_end
    add     x0, x0, :lo12:abi_blob_end
    ret
