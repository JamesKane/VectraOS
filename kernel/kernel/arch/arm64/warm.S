// Warm boot, AArch64: the last instructions of a kernel that is replaced. Written for Athanor; assembly because it turns the MMU and caches off
// and runs code that overwrites the kernel it was called from. Core 0 only, every other core off, interrupts masked (src/WarmStop.swift).
//
// `arch_warm_enter(control)` copies the trampoline below to layout_base + 0x2000 (the layout's first 64 KiB are the handoff's and the kernel's own
// image starts at +0x80000) and branches there. The trampoline:
//   1. (MMU and caches on) cleans and invalidates every range it will read or write: the segments' sources, their destinations, the control
//      page, and the layout's first 512 KiB (the handoff, the range table, itself), so no dirty line of the old kernel can land on the new one and
//      nothing it reads is still only in a cache;
//   2. turns the MMU and caches off: the page tables of the old kernel are in the image it is about to overwrite;
//   3. copies each segment of the new image to its link address and zeroes what the file does not hold (`control` words 4 + 4 i: destination,
//      source, file bytes, memory bytes; the loader's work for a cold boot), then drops the instruction cache and enters at `entry` with x0 = 0
//      at the exception level the kernel runs at, which `_start` takes from there as it takes the loader's entry.
// The control page is core/WarmBoot.swift's.

#define WARM_AT 0x2000

.section .text.warm, "ax", %progbits
.balign 16
.globl arch_warm_enter
.type arch_warm_enter, %function
arch_warm_enter:
    msr     daifset, #0xf
    adrp    x10, layout_base
    add     x10, x10, #WARM_AT
    adr     x11, warm_blob_start
    adr     x12, warm_blob_end
    mov     x13, x10
1:  ldr     x14, [x11], #8
    str     x14, [x13], #8
    cmp     x11, x12
    b.lo    1b
    mov     x11, x10                         // the copy reaches the point of unification, and the instruction cache forgets what was there
2:  dc      cvau, x11
    add     x11, x11, #64
    cmp     x11, x13
    b.lo    2b
    dsb     ish
    ic      iallu
    dsb     ish
    isb
    br      x10
.ltorg
.size arch_warm_enter, . - arch_warm_enter

.balign 8
warm_blob_start:
    mov     x9, x0                           // the control page
    ldr     x1, [x9, #8]                     // segment count
    ldr     x2, [x9, #16]                    // entry
    // 1. clean and invalidate by virtual address (identity), every line the copy touches
    add     x3, x9, #32
    mov     x4, x1
10: cbz     x4, 13f
    ldp     x5, x6, [x3]                     // destination, source
    ldp     x7, x8, [x3, #16]                // file bytes, memory bytes
    add     x8, x5, x8                       // destination's end
    bic     x10, x5, #63
11: dc      civac, x10
    add     x10, x10, #64
    cmp     x10, x8
    b.lo    11b
    add     x8, x6, x7                       // source's end
    bic     x10, x6, #63
12: dc      civac, x10
    add     x10, x10, #64
    cmp     x10, x8
    b.lo    12b
    add     x3, x3, #32
    sub     x4, x4, #1
    b       10b
13: adr     x10, warm_blob_start             // this runs in the copy, so its own place says where the layout is
    sub     x10, x10, #WARM_AT
    add     x8, x10, #0x80000
14: dc      civac, x10
    add     x10, x10, #64
    cmp     x10, x8
    b.lo    14b
    mov     x10, x9
    add     x8, x9, #4096
15: dc      civac, x10
    add     x10, x10, #64
    cmp     x10, x8
    b.lo    15b
    dsb     sy
    // 2. the MMU, the data cache, the instruction cache and WXN off
    mrs     x10, sctlr_el1
    ldr     x11, =((1 << 0) | (1 << 2) | (1 << 12) | (1 << 19))
    bic     x10, x10, x11
    msr     sctlr_el1, x10
    isb
    tlbi    vmalle1
    dsb     sy
    isb
    // 3. the segments
    add     x3, x9, #32
    mov     x4, x1
20: cbz     x4, 29f
    ldp     x5, x6, [x3]
    ldp     x7, x8, [x3, #16]
    sub     x8, x8, x7                       // bytes to zero after the file's
21: cmp     x7, #8
    b.lo    22f
    ldr     x10, [x6], #8
    str     x10, [x5], #8
    sub     x7, x7, #8
    b       21b
22: cbz     x7, 23f
    ldrb    w10, [x6], #1
    strb    w10, [x5], #1
    sub     x7, x7, #1
    b       22b
23: tst     x5, #7                           // zero bytes up to a word, then words, then the rest
    b.eq    24f
    cbz     x8, 26f
    strb    wzr, [x5], #1
    sub     x8, x8, #1
    b       23b
24: cmp     x8, #8
    b.lo    25f
    str     xzr, [x5], #8
    sub     x8, x8, #8
    b       24b
25: cbz     x8, 26f
    strb    wzr, [x5], #1
    sub     x8, x8, #1
    b       25b
26: add     x3, x3, #32
    sub     x4, x4, #1
    b       20b
29: dsb     sy
    ic      iallu
    dsb     sy
    isb
    mov     x0, xzr
    br      x2
.ltorg
warm_blob_end:
.size warm_blob_start, . - warm_blob_start
