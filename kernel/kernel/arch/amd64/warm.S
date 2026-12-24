// Warm boot, amd64: the last instructions of a kernel that is replaced. Written for Athanor; assembly because it loads CR3 and runs code that
// overwrites the kernel it was called from. Core 0 only (the new kernel takes whichever core enters for the boot core), every other core halted with
// interrupts off (src-amd64/WarmStop.swift).
//
// `arch_warm_enter(control)` builds identity page tables for the first 512 GiB (1 GiB pages, writable, executable) at layout_base + 0x4000 and 0x5000,
// copies the trampoline below to layout_base + 0x2000 (the layout's first 64 KiB are the handoff's: the kernel's own image starts at +0x80000) and jumps there.
// The old kernel's tables are in the image about to be overwritten; these are not. The trampoline loads them, then copies each segment of the new image
// to its link address and zeroes what the file does not hold (`control` words 4 + 4 i: destination, source, file bytes, memory bytes; the loader's work
// for a cold boot: start.S does not clear .bss), and enters at `entry` with rdi = 0, interrupts off, as the loader's entry does.
// The control page is core/WarmBoot.swift's.

.section .text.warm, "ax", @progbits
.globl arch_warm_enter
.type arch_warm_enter, @function
arch_warm_enter:
    cli
    cld
    mov     %rdi, %r12                          // the control page
    lea     layout_base + 0x4000(%rip), %r8     // the PML4; its PDPT follows a page on
    mov     %r8, %rdi
    xor     %eax, %eax
    mov     $1024, %ecx
    rep stosq                                   // both pages zero
    lea     0x1000(%r8), %r9
    mov     %r9, %rax
    or      $3, %rax
    mov     %rax, (%r8)
    xor     %ecx, %ecx
1:  mov     %rcx, %rax
    shl     $30, %rax
    or      $0x83, %rax                         // present, writable, 1 GiB page
    mov     %rax, (%r9,%rcx,8)
    inc     %ecx
    cmp     $512, %ecx
    jb      1b
    lea     warm_blob_start(%rip), %rsi
    lea     warm_blob_end(%rip), %rcx
    sub     %rsi, %rcx
    lea     layout_base + 0x2000(%rip), %rdi
    mov     %rdi, %rbx
    rep movsb
    mov     %r12, %rdi
    mov     %r8, %rax
    jmp     *%rbx

.balign 16
warm_blob_start:
    mov     %cr4, %rcx
    mov     %rcx, %rdx
    and     $~0x80, %rdx                        // CR4.PGE off then back: no global translation of the old kernel's survives
    mov     %rdx, %cr4
    mov     %rax, %cr3
    mov     %rcx, %cr4
    mov     %rdi, %r9                           // the control page
    mov     8(%r9), %r10                        // segment count
    mov     16(%r9), %r11                       // entry
    lea     32(%r9), %r8                        // segment table
2:  test    %r10, %r10
    jz      3f
    mov     (%r8), %rdi                         // destination
    mov     8(%r8), %rsi                        // source
    mov     16(%r8), %rcx                       // file bytes
    mov     24(%r8), %rdx                       // memory bytes
    sub     %rcx, %rdx                          // bytes to zero
    rep movsb
    mov     %rdx, %rcx
    xor     %eax, %eax
    rep stosb
    add     $32, %r8
    dec     %r10
    jmp     2b
3:  xor     %edi, %edi
    jmp     *%r11
warm_blob_end:
.size arch_warm_enter, . - arch_warm_enter

// The other cores' end. `arch_warm_park_install()` (core 0, before it asks the others) copies the park blob to layout_base + 0x3000, between the trampoline
// and its tables, which neither the copy nor the new kernel writes before it starts the cores again with INIT and SIPI. `arch_warm_park(word)` (every
// other core) serializes (a write to CR3: the blob's bytes were written by another core), turns interrupts off and jumps there; the blob's first
// instruction sets `word` to 1 and the rest is `hlt` in a loop, so once core 0 reads 1 the core runs nothing the copy can overwrite.
.globl arch_warm_park_install
.type arch_warm_park_install, @function
arch_warm_park_install:
    cld
    lea     park_blob_start(%rip), %rsi
    lea     park_blob_end(%rip), %rcx
    sub     %rsi, %rcx
    lea     layout_base + 0x3000(%rip), %rdi
    rep movsb
    mfence
    ret
.size arch_warm_park_install, . - arch_warm_park_install

.globl arch_warm_park
.type arch_warm_park, @function
arch_warm_park:
    cli
    mov     %cr3, %rax
    mov     %rax, %cr3
    lea     layout_base + 0x3000(%rip), %rax
    jmp     *%rax
park_blob_start:
    movq    $1, (%rdi)
1:  hlt
    jmp     1b
park_blob_end:
.size arch_warm_park, . - arch_warm_park
