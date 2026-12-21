// The kernel's C-callable machine helpers, amd64 (include/arch.h). Assembly because Swift has no port I/O, no control registers and no
// string instructions it is sure to emit.
.section .text, "ax", @progbits

.globl arch_outb
arch_outb:
    mov     %edi, %edx
    mov     %esi, %eax
    out     %al, %dx
    ret

.globl arch_outw
arch_outw:
    mov     %edi, %edx
    mov     %esi, %eax
    out     %ax, %dx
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

// void arch_clflush_range(address, length): every 64-byte line the range touches is written back and dropped; mfence orders it before what follows.
.globl arch_clflush_range
arch_clflush_range:
    lea     (%rdi,%rsi), %rsi
    and     $-64, %rdi
1:  clflush (%rdi)
    add     $64, %rdi
    cmp     %rsi, %rdi
    jb      1b
    mfence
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

.globl arch_sync_icache
arch_sync_icache:
    ret

.globl arch_abi_blob_start
arch_abi_blob_start:
    lea     abi_blob_start(%rip), %rax
    ret
.globl arch_abi_blob_end
arch_abi_blob_end:
    lea     abi_blob_end(%rip), %rax
    ret
.globl arch_vm_blob_start
arch_vm_blob_start:
    lea     vm_blob_start(%rip), %rax
    ret
.globl arch_vm_blob_end
arch_vm_blob_end:
    lea     vm_blob_end(%rip), %rax
    ret

.globl arch_cr2
arch_cr2:
    mov     %cr2, %rax
    ret

.globl arch_mmio_write32
arch_mmio_write32:
    mov     %esi, (%rdi)
    ret
.globl arch_mmio_read32
arch_mmio_read32:
    mov     (%rdi), %eax
    ret
.globl arch_wrmsr
arch_wrmsr:                                  // (msr, value)
    mov     %edi, %ecx
    mov     %esi, %eax
    mov     %rsi, %rdx
    shr     $32, %rdx
    wrmsr
    ret
.globl arch_rdmsr
arch_rdmsr:
    mov     %edi, %ecx
    rdmsr
    shl     $32, %rdx
    or      %rdx, %rax
    ret
.globl arch_cpuid_ecx1
arch_cpuid_ecx1:                             // CPUID.1:ECX
    push    %rbx
    mov     $1, %eax
    xor     %ecx, %ecx
    cpuid
    mov     %ecx, %eax
    pop     %rbx
    ret
.globl arch_thr_blob_start
arch_thr_blob_start:
    lea     thr_blob_start(%rip), %rax
    ret
.globl arch_thr_blob_end
arch_thr_blob_end:
    lea     thr_blob_end(%rip), %rax
    ret

// void arch_fp_save(area), arch_fp_restore(area): a thread's x87/SSE state (fxsave, 512 bytes, 16-aligned). The kernel uses none (it is built
// without SSE), so the registers hold the user's state from the entry to the exit; the scheduler saves them as a thread leaves a core.
.globl arch_fp_save
arch_fp_save:
    fxsave64 (%rdi)
    ret
.globl arch_fp_restore
arch_fp_restore:
    fxrstor64 (%rdi)
    ret

// The random source (core/Random.swift). uint64_t arch_rdrand(uint64_t *out), arch_rdseed: 1 with a value stored, 0 when the instruction
// answered nothing ten times (it may, under load: CF clear). uint32_t arch_cpuid_ebx7(): CPUID.(7,0):EBX, where RDSEED is bit 18.
.section .text, "ax", @progbits
.globl arch_rdrand
arch_rdrand:
    mov     $10, %ecx
1:  rdrand  %rax
    jc      2f
    dec     %ecx
    jnz     1b
    xor     %eax, %eax
    ret
2:  mov     %rax, (%rdi)
    mov     $1, %eax
    ret
.globl arch_rdseed
arch_rdseed:
    mov     $10, %ecx
1:  rdseed  %rax
    jc      2f
    pause
    dec     %ecx
    jnz     1b
    xor     %eax, %eax
    ret
2:  mov     %rax, (%rdi)
    mov     $1, %eax
    ret
.globl arch_cpuid_ebx7
arch_cpuid_ebx7:
    push    %rbx
    xor     %eax, %eax
    cpuid
    cmp     $7, %eax
    jb      1f
    mov     $7, %eax
    xor     %ecx, %ecx
    cpuid
    mov     %ebx, %eax
    pop     %rbx
    ret
1:  xor     %eax, %eax
    pop     %rbx
    ret
// uint64_t arch_random_state(void): 64 zeroed bytes the generator keeps across Kernel.boot (its key and counter).
.globl arch_random_state
arch_random_state:
    lea     random_state(%rip), %rax
    ret
.section .bss.random_state, "aw", @nobits
.balign 64
random_state:
    .skip   64
