// The ABI's first user, amd64: a ring-3 program (position independent, copied to 0x20_0000_0000, the user window's first address) that calls
// the four cap_* calls through `syscall` with the numbers of include/athanor/abi.h and checks what comes back. rax is the status and
// rdi, rsi, rdx the results. It finds its two handles at DATA (a live endpoint capability with GRANT and INSPECT, and one whose object was
// destroyed), counts the checks that hold in r14 and all of them in r15, and reports with call 0xff, which exists only for this test.
// The same 17 checks as arm64's abi_test.S.
#define DATA 0x2000100000
.section .rodata.user, "a", @progbits
.globl abi_blob_start
.globl abi_blob_end
.macro chk reg, val
    inc     %r15
    xor     %r9d, %r9d
    cmp     $\val, \reg
    sete    %r9b
    add     %r9, %r14
.endm
abi_blob_start:
    movabs  $DATA, %rbx
    mov     0(%rbx), %r12                    // the live capability
    mov     8(%rbx), %r13                    // the one whose object is gone
    xor     %r14d, %r14d
    xor     %r15d, %r15d
    mov     $4, %eax                         // cap_info(live): ok, kind Endpoint (5), rights GRANT|INSPECT (5)
    mov     %r12, %rdi
    syscall
    mov     %rdi, %r10
    mov     %rsi, %r8
    chk     %rax, 0
    chk     %r10, 5
    chk     %r8, 5
    mov     $4, %eax                         // cap_info(null): BadHandle
    xor     %edi, %edi
    syscall
    chk     %rax, 1
    mov     $3, %eax                         // cap_copy(dead object's capability): Revoked
    mov     %r13, %rdi
    mov     $1, %esi
    syscall
    chk     %rax, 0x0e
    mov     $2, %eax                         // cap_attenuate(live, GRANT): ok, and the rights are now 1
    mov     %r12, %rdi
    mov     $1, %esi
    syscall
    chk     %rax, 0
    mov     $4, %eax
    mov     %r12, %rdi
    syscall
    mov     %rsi, %r8
    chk     %rax, 0
    chk     %r8, 1
    mov     $2, %eax                         // cap_attenuate(live, INSPECT): NoRights, rights only shrink
    mov     %r12, %rdi
    mov     $4, %esi
    syscall
    chk     %rax, 2
    mov     $2, %eax                         // cap_attenuate(live, a right no kind has): Invalid
    mov     %r12, %rdi
    mov     $0x100000, %esi
    syscall
    chk     %rax, 3
    mov     $3, %eax                         // cap_copy(live, GRANT): ok, a new handle
    mov     %r12, %rdi
    mov     $1, %esi
    syscall
    mov     %rdi, %rbp
    chk     %rax, 0
    inc     %r15                             // the new handle is not null and not the old one
    xor     %r9d, %r9d
    xor     %r10d, %r10d
    test    %rbp, %rbp
    setne   %r9b
    cmp     %r12, %rbp
    setne   %r10b
    and     %r10, %r9
    add     %r9, %r14
    mov     $1, %eax                         // cap_close(new): ok; again: Revoked; cap_info(new): Revoked
    mov     %rbp, %rdi
    syscall
    chk     %rax, 0
    mov     $1, %eax
    mov     %rbp, %rdi
    syscall
    chk     %rax, 0x0e
    mov     $4, %eax
    mov     %rbp, %rdi
    syscall
    chk     %rax, 0x0e
    mov     $99, %eax                        // a number that is not a call: Unsupported
    syscall
    chk     %rax, 6
    xor     %eax, %eax                       // 0 is never a call
    syscall
    chk     %rax, 6
    mov     $0xff, %eax                      // report
    mov     %r14, %rdi
    mov     %r15, %rsi
    syscall
1:  jmp     1b
abi_blob_end:

// Where it is, for the test: with it here, a kernel whose tests are off links none of this file.
.section .text
.globl arch_abi_blob_start
arch_abi_blob_start:
    lea     abi_blob_start(%rip), %rax
    ret
.globl arch_abi_blob_end
arch_abi_blob_end:
    lea     abi_blob_end(%rip), %rax
    ret
