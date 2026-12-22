// The user side of a system call, arm64: `ath_call(block)` loads the call number and six arguments from block[0..6], makes the call, and
// stores the status and four results into block[0..4]. Assembly because Swift has no `svc`. It saves and restores x19 to x29 itself:
// the ipc calls may clobber them (the short frame, abi.h), and its Swift caller may not assume they do.
    .text
    .globl ath_call
ath_call:
    stp     x29, x30, [sp, #-96]!
    stp     x19, x20, [sp, #16]
    stp     x21, x22, [sp, #32]
    stp     x23, x24, [sp, #48]
    stp     x25, x26, [sp, #64]
    stp     x27, x28, [sp, #80]
    mov     x9, x0
    ldr     x8, [x9]
    ldr     x0, [x9, #8]
    ldr     x1, [x9, #16]
    ldr     x2, [x9, #24]
    ldr     x3, [x9, #32]
    ldr     x4, [x9, #40]
    ldr     x5, [x9, #48]
    svc     #0
    str     x0, [x9]
    str     x1, [x9, #8]
    str     x2, [x9, #16]
    str     x3, [x9, #24]
    str     x4, [x9, #32]
    ldp     x19, x20, [sp, #16]
    ldp     x21, x22, [sp, #32]
    ldp     x23, x24, [sp, #48]
    ldp     x25, x26, [sp, #64]
    ldp     x27, x28, [sp, #80]
    ldp     x29, x30, [sp], #96
    ret

// uint64_t ath_thread_word(void): the word the thread pointer points at.
    .globl ath_thread_word
ath_thread_word:
    mrs     x0, tpidr_el0
    ldr     x0, [x0]
    ret

// void ath_touch(uint64_t address): a load the compiler cannot drop (a deliberate fault).
    .globl ath_touch
ath_touch:
    ldr     x0, [x0]
    ret

    .globl _start
_start:
    bl      user_main                    // x0: the domain's handle; the stack is the kernel's
1:  b       1b

// void ath_thread_leave(domain, stack, length): vm_unmap of the calling thread's own stack, then thread_exit, using no stack. The kernel keeps
// every register but the results over the call.
    .globl ath_thread_leave
ath_thread_leave:
    mov     x8, #7
    svc     #0
1:  mov     x0, #0
    mov     x8, #12
    svc     #0
    b       1b
