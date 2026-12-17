// The kernel's C-callable machine helpers, amd64 (include/arch.h). Assembly because Swift has no port I/O, no control registers and no
// string instructions it is sure to emit.
.section .text, "ax", @progbits

.globl arch_outb
arch_outb:
    mov     %edi, %edx
    mov     %esi, %eax
    out     %al, %dx
    ret

.globl arch_inb
arch_inb:
    mov     %edi, %edx
    xor     %eax, %eax
    in      %dx, %al
    ret

.globl arch_zero_page
arch_zero_page:
    xor     %eax, %eax
    mov     $512, %ecx
    rep stosq
    ret

.globl arch_boot_pdpt
arch_boot_pdpt:
    lea     boot_pdpt(%rip), %rax
    ret

.globl arch_dmap_pool
arch_dmap_pool:
    lea     dmap_pool(%rip), %rax
    ret

.globl arch_tlb_flush_all
arch_tlb_flush_all:
    mov     %cr3, %rax
    mov     %rax, %cr3
    ret

.globl arch_rdtsc
arch_rdtsc:
    rdtsc
    shl     $32, %rdx
    or      %rdx, %rax
    ret

.globl arch_pause
arch_pause:
    pause
    ret

.globl arch_invlpg
arch_invlpg:
    invlpg  (%rdi)
    ret

.globl arch_set_cr3
arch_set_cr3:
    mov     %rdi, %cr3
    ret

.globl arch_boot_pml4
arch_boot_pml4:
    lea     boot_pml4(%rip), %rax
    ret
