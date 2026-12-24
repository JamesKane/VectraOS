// The application processors' first instructions, amd64. Assembly because they run in real mode, then protected mode, then long mode:
// a SIPI starts a core at a page below 1 MiB with CS:IP = vector*0x100:0, so the kernel copies this blob there (and patches its data
// fields: the core's index, stack, entry and tables) and sends INIT and two SIPIs. The blob is position independent. Layout, fixed
// because Swift patches it by offset: 0x00 a jump over the data, 0x08 the GDT register (limit, base), 0x10 and 0x18 far pointers (32-bit
// offset, selector) for the jump into protected mode and into long mode, 0x20 the page-table root (CR3), 0x28 the stack, 0x30 the entry
// point (64-bit, called with rdi = the core), 0x38 the core's index, 0x40 the GDT (null, 64-bit code 0x08, data 0x10, 32-bit code 0x18).
// Code starts at 0x80.
.section .rodata.ap, "a", @progbits
.globl ap_blob_start
.globl ap_blob_end
ap_blob_start:
.Lstart:
.code16
    jmp     .Lreal
    .org    .Lstart + 0x08
    .skip   6                                // gdtr
    .org    .Lstart + 0x10
    .skip   6                                // far pointer: protected mode
    .org    .Lstart + 0x18
    .skip   6                                // far pointer: long mode
    .org    .Lstart + 0x20
    .quad   0                                // cr3
    .quad   0                                // stack
    .quad   0                                // entry
    .quad   0                                // core
    .quad   0                                // gdt: null
    .quad   0x00af9a000000ffff               // 0x08 64-bit code
    .quad   0x00cf92000000ffff               // 0x10 data
    .quad   0x00cf9a000000ffff               // 0x18 32-bit code
    .org    .Lstart + 0x80
.Lreal:
    cli
    cld
    mov     %cs, %ax
    mov     %ax, %ds
    movzwl  %ax, %ebx
    shl     $4, %ebx                         // ebx = this page's address, kept through the switch to protected mode
    lgdtl   0x08
    mov     %cr0, %eax
    or      $1, %eax
    mov     %eax, %cr0
    ljmpl   *0x10
.code32
.globl ap_protected
ap_protected:
    mov     $0x10, %ax
    mov     %ax, %ds
    mov     %ax, %es
    mov     %ax, %ss
    mov     %cr4, %eax
    or      $0x620, %eax                     // PAE, OSFXSR, OSXMMEXCPT
    mov     %eax, %cr4
    mov     0x20(%ebx), %eax
    mov     %eax, %cr3
    mov     $0xc0000080, %ecx
    rdmsr
    or      $0x900, %eax                     // LME and NXE
    wrmsr
    mov     %cr0, %eax
    or      $0x80010002, %eax                // PG, WP and MP (EM stays clear)
    mov     %eax, %cr0
    ljmpl   *0x18(%ebx)
.code64
ap_long:
    mov     $0x10, %ax
    mov     %ax, %ds
    mov     %ax, %es
    mov     %ax, %ss
    lea     .Lstart(%rip), %rbx
    mov     0x28(%rbx), %rsp
    mov     0x38(%rbx), %rdi
    mov     0x30(%rbx), %rax
    jmp     *%rax
.balign 8
.globl ap_protected_offset
ap_protected_offset:
    .quad   ap_protected - .Lstart
.globl ap_long_offset
ap_long_offset:
    .quad   ap_long - .Lstart
ap_blob_end:

.section .text
.globl arch_ap_blob_start
arch_ap_blob_start:
    lea     ap_blob_start(%rip), %rax
    ret
.globl arch_ap_blob_end
arch_ap_blob_end:
    lea     ap_blob_end(%rip), %rax
    ret
.globl arch_ap_protected_offset
arch_ap_protected_offset:
    mov     ap_protected_offset(%rip), %rax
    ret
.globl arch_ap_long_offset
arch_ap_long_offset:
    mov     ap_long_offset(%rip), %rax
    ret
