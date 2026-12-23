// An EL0 program that lives in its own address space (position independent; the kernel maps it, read and execute, at the domain's first
// free address). It is given three regions at fixed places: D, four pages of zero-filled read-write memory; R, one page of read-only
// memory; U, an address nothing maps. It reads and writes them and checks what comes back; a read of U and a write to R fault, and the
// kernel refuses both and steps over the instruction, so the program also checks that the refused load changed nothing.
// D = 0x2000001000, R = 0x2000005000, U = 0x7ffffff000 (userBase 128 GiB, one code page first).
.section .rodata.user, "a", %progbits
.globl vm_blob_start
.globl vm_blob_end
.macro chk reg, val
    add     x21, x21, #1
    cmp     \reg, #\val
    cset    x9, eq
    add     x20, x20, x9
.endm
vm_blob_start:
    ldr     x0, =0x2000001000
    ldr     x1, =0x2000005000
    ldr     x2, =0x7ffffff000
    mov     x20, #0
    mov     x21, #0
    ldr     x10, [x0, #0x1000]               // untouched zero-fill memory reads as zero
    chk     x10, 0
    mov     x11, #0xabc
    str     x11, [x0, #0x1000]
    ldr     x10, [x0, #0x1000]
    chk     x10, 0xabc                       // what was written is read back
    mov     x11, #0x777
    str     x11, [x0, #0x3000]               // the first touch of a page may be a write
    ldr     x10, [x0, #0x3000]
    chk     x10, 0x777
    ldr     x10, [x0, #0x2000]               // a page nobody wrote is still zero
    chk     x10, 0
    ldr     x10, [x1]                        // the read-only page reads as zero
    chk     x10, 0
    mov     x11, #0x1
    str     x11, [x1]                        // a write to it faults (refused) ...
    ldr     x10, [x1]                        // ... and it did not change
    chk     x10, 0
    mov     x13, #0x55
    ldr     x13, [x2]                        // a load from nowhere faults (refused): x13 keeps its value
    chk     x13, 0x55
    mov     x8, #0xff
    mov     x0, x20
    mov     x1, x21
    svc     #0
1:  b       1b
.ltorg
vm_blob_end:

// Where it is, for the test: with it here, a kernel whose tests are off links none of this file.
.section .text
.globl arch_vm_blob_start
arch_vm_blob_start:
    adrp    x0, vm_blob_start
    add     x0, x0, :lo12:vm_blob_start
    ret
.globl arch_vm_blob_end
arch_vm_blob_end:
    adrp    x0, vm_blob_end
    add     x0, x0, :lo12:vm_blob_end
    ret
