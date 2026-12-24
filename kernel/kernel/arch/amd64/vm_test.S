// A ring-3 program that lives in its own address space (position independent; the kernel maps it, read and execute, at the domain's first
// free address). It is given three regions at fixed places: D, four pages of zero-filled read-write memory; R, one page of read-only
// memory; U, an address nothing maps. It reads and writes them and checks what comes back; a read of U and a write to R fault, and the
// kernel refuses both and steps over the instruction (every faulting instruction here is 3 bytes: the harness steps by that), so the
// program also checks that the refused load changed nothing.
// D = 0x2000001000, R = 0x2000005000, U = 0x7ffffff000 (userBase 128 GiB, one code page first). The same 7 checks as arm64's vm_test.S.
.section .rodata.user, "a", @progbits
.globl vm_blob_start
.globl vm_blob_end
.macro chk reg, val
    inc     %r15
    xor     %r9d, %r9d
    cmp     $\val, \reg
    sete    %r9b
    add     %r9, %r14
.endm
vm_blob_start:
    movabs  $0x2000001000, %rax
    movabs  $0x2000005000, %rcx
    movabs  $0x7ffffff000, %rdx
    xor     %r14d, %r14d
    xor     %r15d, %r15d
    mov     0x1000(%rax), %r10               // untouched zero-fill memory reads as zero
    chk     %r10, 0
    mov     $0xabc, %r11d
    mov     %r11, 0x1000(%rax)
    mov     0x1000(%rax), %r10
    chk     %r10, 0xabc                      // what was written is read back
    mov     $0x777, %r11d
    mov     %r11, 0x3000(%rax)               // the first touch of a page may be a write
    mov     0x3000(%rax), %r10
    chk     %r10, 0x777
    mov     0x2000(%rax), %r10               // a page nobody wrote is still zero
    chk     %r10, 0
    mov     (%rcx), %r10                     // the read-only page reads as zero
    chk     %r10, 0
    mov     $1, %r11d
    mov     %r11, (%rcx)                     // a write to it faults (refused) ...
    mov     (%rcx), %r10                     // ... and it did not change
    chk     %r10, 0
    mov     $0x55, %r13d
    mov     (%rdx), %r13                     // a load from nowhere faults (refused): r13 keeps its value
    chk     %r13, 0x55
    mov     $0xff, %eax
    mov     %r14, %rdi
    mov     %r15, %rsi
    syscall
1:  jmp     1b
vm_blob_end:

// Where it is, for the test: with it here, a kernel whose tests are off links none of this file.
.section .text
.globl arch_vm_blob_start
arch_vm_blob_start:
    lea     vm_blob_start(%rip), %rax
    ret
.globl arch_vm_blob_end
arch_vm_blob_end:
    lea     vm_blob_end(%rip), %rax
    ret
