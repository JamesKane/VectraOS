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

// xstate_on: this core's CR4.OSXSAVE, and XCR0 = 7 (x87, SSE and AVX), which lets programs run AVX and xsave cover its registers. The boot core
// calls it from _start (a warm boot's too) and each other core from ap_entry. A CPU without XSAVE or AVX is left as it is: the boot core then
// stops with a line that says so (Crucible.lacks). Keeps rdi; the others it uses are free at both calls.
.globl xstate_on
xstate_on:
    mov     $1, %eax
    xor     %ecx, %ecx
    cpuid
    and     $(1 << 26 | 1 << 28), %ecx       // XSAVE and AVX
    cmp     $(1 << 26 | 1 << 28), %ecx
    jne     1f
    mov     %cr4, %rax
    or      $(1 << 18), %rax
    mov     %rax, %cr4
    xor     %ecx, %ecx
    xor     %edx, %edx
    mov     $7, %eax
    xsetbv
    mov     $0xd, %eax                       // CPUID.(0xD,1):EAX bit 0: XSAVEOPT
    mov     $1, %ecx
    cpuid
    and     $1, %eax
    mov     %al, has_xsaveopt(%rip)
1:  ret

// uint64_t arch_xsave_bytes(void): the size of the area xsave writes with this core's XCR0 (CPUID.(0xD,0):EBX).
.globl arch_xsave_bytes
arch_xsave_bytes:
    push    %rbx
    mov     $0xd, %eax
    xor     %ecx, %ecx
    cpuid
    mov     %ebx, %eax
    pop     %rbx
    ret

// void arch_fp_save(area), arch_fp_restore(area): a thread's x87, SSE and AVX state in XSAVE's standard format: 512 bytes of x87 and SSE, a
// 64-byte header, the upper halves of ymm0 to ymm15; 832 bytes, 64-aligned. The kernel uses none of these registers (it is built without SSE), so
// they hold the user's state from the entry to the exit; the scheduler saves them as a thread leaves a core.
//
// The header's first word (XSTATE_BV) says which components the area holds. One that is in its initial state is not written, its bit is clear and
// its bytes are stale; xrstor gives it the initial state from the bit alone. MXCSR is the exception: xrstor loads it from the area whatever the
// bits say, and both saves always write it.
//
// xsaveopt also skips a component this core has not modified since its last xrstor, when that was from this same address at this same privilege:
// the area is then taken to hold it. It does here. A core saves only the thread it restored last (Kernel.switchTo restores on every switch in,
// Scheduler.leave saves on the switch out, and nothing else runs xrstor), and nobody else writes the area in between. So a thread that has been on
// another core is restored here, from what that core saved, before it is saved here again; and a page that comes back as another thread's, with a
// new initial area, is restored before it is saved too.
.globl arch_fp_save
arch_fp_save:
    mov     $7, %eax
    xor     %edx, %edx
    cmpb    $0, has_xsaveopt(%rip)
    je      1f
    xsaveopt64 (%rdi)
    ret
1:  xsave64 (%rdi)
    ret
.globl arch_fp_restore
arch_fp_restore:
    mov     $7, %eax
    xor     %edx, %edx
    xrstor64 (%rdi)
    ret
.section .data.has_xsaveopt, "aw", @progbits
has_xsaveopt:
    .byte   0
.section .text, "ax", @progbits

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
