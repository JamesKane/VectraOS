// Kernel entry, amd64: the UEFI loader's Athanor profile enters here (boot/arch/amd64/enter_flat.S) in long mode on firmware's own
// identity map, interrupts off, rdi = 0. Written for Athanor; assembly because it loads the GDT and CR3 and sets control bits,
// which Swift cannot say. The kernel keeps no firmware table: the first thing it does is stand on its own (GDT, page tables, stack).
//
// Memory layout (include/handoff.h): layout_base holds the image at +0x80000, the handoff at +0x10000. It is in no GiB but one of RAM.
// Page tables: PML4[0] -> one PDPT of 1 GiB pages. GiB 0 and 1 (low RAM) write-back,
// GiB 2 and 3 (the PCI and APIC holes) uncached, GiB 4 to 6 write-back, never executable. The layout's GiB has a table
// of its own, layout_pd: LAYOUT_BYTES in 2 MiB pages, executable, and in GiB 0 or 1 the rest of that GiB as before.
// Everything else, the rest of a later GiB with the layout among it, is mapped by the Crucible's mapDirect from the range table.

#include "handoff.h"
#define STACK_SIZE 0x10000

.section .text.boot, "ax", @progbits
.globl _start
.type _start, @function
_start:
    cli
    cld
    lea     boot_stack_top(%rip), %rsp
    // The page tables, built in place: a loop over the first 7 GiB (see above).
    lea     boot_pdpt(%rip), %rdi
    xor     %ecx, %ecx
1:  mov     %rcx, %rax
    shl     $30, %rax
    or      $0x83, %rax                      // present, writable, page size (1 GiB)
    cmp     $2, %ecx
    jb      4f
    cmp     $3, %ecx
    ja      4f
    or      $0x18, %rax                      // PCD | PWT: the PCI and APIC holes
4:  mov     $1, %rdx
    shl     $63, %rdx
    or      %rdx, %rax                       // NX
    mov     %rax, (%rdi,%rcx,8)
    inc     %ecx
    cmp     $7, %ecx
    jb      1b
    lea     layout_pd(%rip), %rsi            // the layout's GiB has its own table
    lea     layout_base(%rip), %r8
    mov     %r8, %rcx
    shr     $30, %rcx
    mov     (%rdi,%rcx,8), %rax              // the 1 GiB page it replaces, with the same bits as 2 MiB pages
    lea     3(%rsi), %r9                     // present, writable
    mov     %r9, (%rdi,%rcx,8)
    cmp     $2, %ecx
    jae     7f                               // past GiB 1 nothing but the layout is mapped in it yet
    xor     %ecx, %ecx
6:  mov     %rax, (%rsi,%rcx,8)
    add     $0x200000, %rax
    inc     %ecx
    cmp     $512, %ecx
    jb      6b
7:  mov     %r8, %rcx
    shr     $21, %rcx
    and     $511, %ecx
    lea     (%rsi,%rcx,8), %rsi              // the layout's first entry
    lea     0x83(%r8), %rax                  // present, writable, page size (2 MiB)
    xor     %ecx, %ecx
5:  mov     %rax, (%rsi,%rcx,8)
    add     $0x200000, %rax
    inc     %ecx
    cmp     $(LAYOUT_BYTES >> 21), %ecx
    jb      5b
    lea     boot_pdpt(%rip), %rax
    or      $7, %rax                         // present, writable, user (the leaves below say who may)
    lea     boot_pml4(%rip), %rdi
    mov     %rax, (%rdi)
    // Long-mode controls: NXE (execute-disable in the tables), WP; the GDT; then the new tables.
    mov     $0xc0000080, %ecx
    rdmsr
    or      $(1 << 11), %eax
    wrmsr
    mov     %cr0, %rax
    or      $(1 << 16), %rax
    mov     %rax, %cr0
    mov     %cr4, %rax
    or      $0x600, %rax                    // OSFXSR and OSXMMEXCPT: user SSE, with its state saved per thread
    mov     %rax, %cr4
    mov     %cr0, %rax
    and     $~4, %rax                       // EM clear
    or      $2, %rax                        // MP
    mov     %rax, %cr0
    lea     gdt_descriptor(%rip), %rax
    lgdt    (%rax)
    mov     %rdi, %cr3
    call    xstate_on                       // AVX, if the CPU has it (kernel_main refuses one that has not)
    mov     $0x10, %eax
    mov     %eax, %ds
    mov     %eax, %es
    mov     %eax, %ss
    xor     %eax, %eax
    mov     %eax, %fs
    mov     %eax, %gs
    lea     1f(%rip), %rax
    push    $0x08
    push    %rax
    lretq
1:  xor     %edi, %edi                       // the boot core is core 0
    call    kernel_main
    jmp     arch_halt

.globl arch_halt
.type arch_halt, @function
arch_halt:
    cli
1:  hlt
    jmp     1b

.section .bss
.balign 4096
.globl boot_pml4
boot_pml4:
    .skip   4096
.globl boot_pdpt
boot_pdpt:
    .skip   4096
layout_pd:
    .skip   4096
.globl dmap_pool
dmap_pool:
    .skip   4096 * 64
.balign 16
boot_stack:
    .skip   STACK_SIZE
boot_stack_top:
