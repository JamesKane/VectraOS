// Traps and calls, amd64. Assembly because it saves a thread's registers into a frame, swaps GS, and returns with iretq: things Swift cannot
// say. Every way into the kernel (the `syscall` instruction, an exception, an interrupt) builds the same 22-word frame (the Crucible's,
// crucible/amd64) on the core's kernel stack and calls Swift's `kernel_trap(frame)`; what comes back is a frame to resume, and it is
// always resumed with iretq (sysret's saving is a later measurement). The kernel runs with interrupts masked, as arm64's does.
//
// A frame, lowest address first: rax rbx rcx rdx rsi rdi rbp r8..r15, vector, error, rip, cs, rflags, rsp, ss.
// Per-core data: GS (kernel_gs_base, swapped in by `swapgs` on every entry from user mode) points at that core's `percpu` record:
// +0 the kernel stack top, +8 a scratch for the user stack pointer, +16 the core's index, +24 the callee-saved registers and stack
// pointer `arch_run_frame` saved for `arch_leave_user` (7 words).

#define PERCPU_SIZE 128
#define KSTACK_SIZE 0x4000
#define MAX_CORES 16
// A TSS with its I/O permission bitmap (core/IoPorts.swift): 104 bytes, 8192 bytes of bitmap (a bit a port, set: refused), the byte of ones the
// processor reads past it, and padding to 64 bytes. The segment's limit is the last byte of ones (104 + 8192); the map base is 104 when a
// domain's ports are open, 0xffff (past the limit: no I/O at CPL 3) otherwise.
#define TSS_SIZE 8320
#define TSS_LIMIT 8296

.section .text, "ax", @progbits

// One stub for each vector that has one. The CPU pushes an error code for 8, 10 to 14, 17, 21, 29 and 30; the others get a zero.
.macro isr n, err
.balign 16
isr_\n:
  .if \err == 0
    push    $0
  .endif
    push    $\n
    jmp     trap_common
.endm
.irp n, 0,1,2,3,4,5,6,7,9,15,16,18,19,20,22,23,24,25,26,27,28,31
    isr \n, 0
.endr
.irp n, 8,10,11,12,13,14,17,21,29,30
    isr \n, 1
.endr
.irp n, 32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,255
    isr \n, 0
.endr
// Lines' vectors, 64 to 239 (crucible/amd64's lineVectorBase and lineVectorEnd): one 16-byte stub each, from line_stubs.
.balign 16
line_stubs:
.set vec, 64
.rept 176
.balign 16
    push    $0
    push    $vec
    jmp     trap_common
.set vec, vec + 1
.endr

trap_common:
    testb   $3, 24(%rsp)                     // from user mode (the saved CS's privilege)? then GS is the user's: swap
    jz      1f
    swapgs
1:  push    %r15
    push    %r14
    push    %r13
    push    %r12
    push    %r11
    push    %r10
    push    %r9
    push    %r8
    push    %rbp
    push    %rdi
    push    %rsi
    push    %rdx
    push    %rcx
    push    %rbx
    push    %rax
    cld
    mov     %rsp, %rdi
    call    kernel_trap
trap_resume:                                 // rsp is a frame
    pop     %rax
    pop     %rbx
    pop     %rcx
    pop     %rdx
    pop     %rsi
    pop     %rdi
    pop     %rbp
    pop     %r8
    pop     %r9
    pop     %r10
    pop     %r11
    pop     %r12
    pop     %r13
    pop     %r14
    pop     %r15
    add     $16, %rsp                        // the vector and the error code
    testb   $3, 8(%rsp)                      // to user mode: swap GS back
    jz      2f
    swapgs
2:  iretq

// The `syscall` instruction (LSTAR): rcx = the next instruction, r11 = rflags, rsp is the user's, interrupts masked by FMASK.
.globl syscall_entry
.balign 16
syscall_entry:
    swapgs
    mov     %rsp, %gs:8
    mov     %gs:0, %rsp
    push    $0x23                            // ss
    push    %gs:8                            // the user's rsp
    push    %r11                             // rflags
    push    $0x2b                            // cs
    push    %rcx                             // rip
    push    $0                               // error
    push    $0x100                           // vector: a call (256: no IDT vector is, so it never meets a line's)
    push    %r15
    push    %r14
    push    %r13
    push    %r12
    push    %r11
    push    %r10
    push    %r9
    push    %r8
    push    %rbp
    push    %rdi
    push    %rsi
    push    %rdx
    push    %rcx
    push    %rbx
    push    %rax
    cld
    mov     %rsp, %rdi
    call    kernel_trap
    jmp     trap_resume

// void arch_run_frame(uint64_t frame): leaves the kernel for the user frame (22 words) and RETURNS to this call's caller when the
// program ends in arch_leave_user. The callee-saved registers and the stack pointer wait in this core's percpu record.
.globl arch_run_frame
arch_run_frame:
    mov     %gs:16, %rax
    shl     $7, %rax
    lea     percpu(%rip), %rdx
    add     %rax, %rdx
    mov     %rbx, 24(%rdx)
    mov     %rbp, 32(%rdx)
    mov     %r12, 40(%rdx)
    mov     %r13, 48(%rdx)
    mov     %r14, 56(%rdx)
    mov     %r15, 64(%rdx)
    mov     %rsp, 72(%rdx)
    mov     %rdi, %rsp
    jmp     trap_resume

.globl arch_leave_user                       // from the trap's kernel stack: back to arch_run_frame's caller
arch_leave_user:
    mov     %gs:16, %rax
    shl     $7, %rax
    lea     percpu(%rip), %rdx
    add     %rax, %rdx
    mov     24(%rdx), %rbx
    mov     32(%rdx), %rbp
    mov     40(%rdx), %r12
    mov     48(%rdx), %r13
    mov     56(%rdx), %r14
    mov     64(%rdx), %r15
    mov     72(%rdx), %rsp
    ret

// void arch_run_user(uint64_t entry, uint64_t user_sp): builds a frame for the entry and runs it as arch_run_frame does.
.globl arch_run_user
arch_run_user:
    lea     user_frame(%rip), %rax
    xor     %ecx, %ecx
3:  movq    $0, (%rax,%rcx,8)
    inc     %ecx
    cmp     $22, %ecx
    jb      3b
    mov     %rdi, 17*8(%rax)                 // rip
    movq    $0x2b, 18*8(%rax)                // cs
    movq    $0x202, 19*8(%rax)               // rflags: interrupts on
    mov     %rsi, 20*8(%rax)                 // rsp
    movq    $0x23, 21*8(%rax)                // ss
    mov     %rax, %rdi
    jmp     arch_run_frame

// void arch_cpu_init(uint64_t core): this core's GDT, TSS, IDT, GS and the `syscall` MSRs. The boot core calls it once from Swift; the
// others, once started, do the same.
.globl arch_cpu_init
arch_cpu_init:
    push    %rbx
    mov     %rdi, %r8                        // the core
    mov     %r8, %rax
    shl     $7, %rax
    lea     percpu(%rip), %r9
    add     %rax, %r9                        // this core's percpu record
    mov     %r8, %rax
    inc     %rax
    imul    $KSTACK_SIZE, %rax
    lea     kstacks(%rip), %rdx
    add     %rdx, %rax
    mov     %rax, 0(%r9)                     // the kernel stack top
    mov     %r8, 16(%r9)
    // The TSS: rsp0 is the stack a trap from user mode lands on.
    mov     %r8, %rax
    imul    $TSS_SIZE, %rax
    lea     tss(%rip), %r10
    add     %rax, %r10
    mov     0(%r9), %rax
    mov     %rax, 4(%r10)                    // rsp0
    movw    $0xffff, 102(%r10)               // I/O map base: past the limit: no ports until a domain's are loaded
    lea     104(%r10), %rdi                  // the bitmap: every port refused, and the byte of ones after it
    mov     $0xff, %eax
    mov     $(TSS_SIZE - 104), %ecx
    rep stosb
    // Its descriptor in the GDT, slot 6 + core (16 bytes each).
    mov     %r8, %rax
    shl     $4, %rax
    lea     gdt_tss(%rip), %rdx
    add     %rdx, %rax
    movw    $TSS_LIMIT, 0(%rax)
    mov     %r10, %rdx
    movw    %dx, 2(%rax)
    shr     $16, %rdx
    movb    %dl, 4(%rax)
    movb    $0x89, 5(%rax)                   // present, 64-bit available TSS
    movb    $0, 6(%rax)
    shr     $8, %rdx
    movb    %dl, 7(%rax)
    shr     $8, %rdx
    mov     %edx, 8(%rax)
    movl    $0, 12(%rax)
    lea     gdt_descriptor(%rip), %rax
    lgdt    (%rax)
    lea     idt_descriptor(%rip), %rax
    lidt    (%rax)
    mov     %r8, %rax
    shl     $4, %rax
    add     $0x30, %rax
    ltr     %ax
    // Model-specific registers: SCE, STAR, LSTAR, FMASK, the GS bases.
    mov     $0xc0000080, %ecx
    rdmsr
    or      $1, %eax                         // SCE
    wrmsr
    mov     $0xc0000081, %ecx
    xor     %eax, %eax
    mov     $0x00180008, %edx                // STAR: sysret base 0x18 (user ss 0x23, cs 0x2b), syscall cs 0x08
    wrmsr
    mov     $0xc0000082, %ecx
    lea     syscall_entry(%rip), %rax
    mov     %rax, %rdx
    shr     $32, %rdx
    wrmsr
    mov     $0xc0000084, %ecx
    mov     $0x4700, %eax                    // FMASK: IF, DF, TF, NT
    xor     %edx, %edx
    wrmsr
    mov     $0xc0000101, %ecx                // GS.base: this core's record (we are in the kernel)
    mov     %r9, %rax
    mov     %r9, %rdx
    shr     $32, %rdx
    wrmsr
    mov     $0xc0000102, %ecx                // kernel_gs_base: the user's value, zero
    xor     %eax, %eax
    xor     %edx, %edx
    wrmsr
    pop     %rbx
    ret

// void arch_idt_init(void): the table, once (shared by every core).
.globl arch_idt_init
arch_idt_init:
    lea     idt(%rip), %rdi
    lea     isr_table(%rip), %rsi
    xor     %ecx, %ecx
1:  mov     (%rsi,%rcx,8), %rax
    test    %rax, %rax
    jz      2f
    mov     %rcx, %rdx
    shl     $4, %rdx
    add     %rdi, %rdx
    movw    %ax, 0(%rdx)
    movw    $0x08, 2(%rdx)
    movb    $0, 4(%rdx)
    movb    $0x8e, 5(%rdx)                   // present, interrupt gate
    shr     $16, %rax
    movw    %ax, 6(%rdx)
    shr     $16, %rax
    mov     %eax, 8(%rdx)
    movl    $0, 12(%rdx)
2:  inc     %ecx
    cmp     $256, %ecx
    jb      1b
    ret

.globl arch_apstack_top                       // (core): the stack a started core runs its own code on, apart from its trap stack
arch_apstack_top:
    lea     apstacks(%rip), %rax
    mov     %rdi, %rdx
    inc     %rdx
    imul    $KSTACK_SIZE, %rdx
    add     %rdx, %rax
    ret

// A started core arrives here (arch/amd64/ap.S), in long mode on the trampoline's tables, rdi = its index, on its own stack.
.globl ap_entry
ap_entry:
    mov     %rdi, %r12
    lea     boot_pml4(%rip), %rax
    mov     %rax, %cr3
    call    xstate_on
    call    arch_cpu_init
    push    $0x08
    lea     1f(%rip), %rax
    push    %rax
    lretq
1:  mov     %r12, %rdi
    call    ap_main
    jmp     arch_halt

.globl arch_idle                             // wait for an interrupt with interrupts on, and come back with them off
arch_idle:
    sti
    hlt
    cli
    ret

.globl arch_ap_entry
arch_ap_entry:
    lea     ap_entry(%rip), %rax
    ret

.globl arch_core_index
arch_core_index:
    mov     %gs:16, %rax
    ret

.globl arch_tss                              // (core): that core's TSS
arch_tss:
    imul    $TSS_SIZE, %rdi, %rax
    lea     tss(%rip), %rdx
    add     %rdx, %rax
    ret

.globl arch_ioport_state                     // (core): that core's 64 bytes of I/O port state
arch_ioport_state:
    mov     %rdi, %rax
    shl     $6, %rax
    lea     ioport_state(%rip), %rdx
    add     %rdx, %rax
    ret

.section .data.rel.ro, "aw", @progbits      // addresses, which the loader relocates
.balign 8
isr_table:
.irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49
    .quad   isr_\n
.endr
    .skip   (64 - 50) * 8
.set vec, 0
.rept 176
    .quad   line_stubs + vec * 16
.set vec, vec + 1
.endr
    .skip   (255 - 240) * 8
    .quad   isr_255

.section .data
.balign 16
.globl gdt
gdt:
    .quad   0                                // 0x00
    .quad   0x00af9a000000ffff               // 0x08 kernel code, 64-bit
    .quad   0x00cf92000000ffff               // 0x10 kernel data
    .quad   0x00cff2000000ffff               // 0x18 (user data for a 32-bit sysret; unused)
    .quad   0x00cff2000000ffff               // 0x20 user data
    .quad   0x00affa000000ffff               // 0x28 user code, 64-bit
gdt_tss:
    .skip   16 * MAX_CORES                   // 0x30 + 16 * core: that core's TSS
gdt_end:
// A descriptor is a 2-byte limit and an address, which is 8-aligned: a warm boot relocates no other word.
.balign 8
    .skip   6
.globl gdt_descriptor
gdt_descriptor:
    .word   gdt_end - gdt - 1
    .quad   gdt
.balign 8
    .skip   6
idt_descriptor:
    .word   256 * 16 - 1
    .quad   idt

.section .bss
.balign 4096
idt:
    .skip   256 * 16
.balign 64
.globl percpu
percpu:
    .skip   PERCPU_SIZE * MAX_CORES
.balign 64
tss:
    .skip   TSS_SIZE * MAX_CORES
.balign 64
ioport_state:                                // (core/IoPorts.swift) per core: the domain record's ports word it runs, the version loaded, the bitmap words dirtied [first, end)
    .skip   64 * MAX_CORES
user_frame:
    .skip   22 * 8
.balign 4096
kstacks:
    .skip   KSTACK_SIZE * (MAX_CORES + 1)
.balign 4096
apstacks:
    .skip   KSTACK_SIZE * (MAX_CORES + 1)
