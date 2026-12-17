// arm64 entry for a kernel that runs flat: linked at the address it is loaded at, entered with the MMU and caches
// off at the exception level firmware used, which it leaves itself (the Athanor profile, Loader/AthanorProfile.swift).
// Assembly because it changes the translation regime and reads system registers.
// The other functions are one-instruction accessors the profile needs: the loader runs before any driver.
//
// The sequence in croi_arch_enter_flat is the one of ../Athanor-workspace's boot/stub.c (the board's bring-up),
// which follows enter.S here.

// uint64_t croi_arch_mpidr(void)
.globl croi_arch_mpidr
.type croi_arch_mpidr, %function
croi_arch_mpidr:
    mrs     x0, mpidr_el1
    ret
.size croi_arch_mpidr, . - croi_arch_mpidr

// uint64_t croi_arch_cntfrq(void)
.globl croi_arch_cntfrq
.type croi_arch_cntfrq, %function
croi_arch_cntfrq:
    mrs     x0, cntfrq_el0
    ret
.size croi_arch_cntfrq, . - croi_arch_cntfrq

// uint32_t croi_arch_mmio_read32(uint64_t addr) / void croi_arch_mmio_write32(uint64_t addr, uint32_t value)
.globl croi_arch_mmio_read32
.type croi_arch_mmio_read32, %function
croi_arch_mmio_read32:
    ldr     w0, [x0]
    ret
.size croi_arch_mmio_read32, . - croi_arch_mmio_read32

.globl croi_arch_mmio_write32
.type croi_arch_mmio_write32, %function
croi_arch_mmio_write32:
    str     w1, [x0]
    ret
.size croi_arch_mmio_write32, . - croi_arch_mmio_write32

// [[noreturn]] void croi_arch_enter_flat(uint64_t entry)
// After ExitBootServices, interrupts masked, the kernel's image and the handoff cleaned to the point of coherency.
// Turns this level's MMU, caches and WXN off (the loader is identity mapped, so it keeps running), invalidates the
// instruction cache, and jumps with x0 = 0.
.globl croi_arch_enter_flat
.type croi_arch_enter_flat, %function
croi_arch_enter_flat:
    mov     x16, x0
    msr     daifset, #0xf
    mrs     x1, CurrentEL
    lsr     x1, x1, #2
    cmp     x1, #2
    b.ne    1f
    mrs     x2, sctlr_el2
    ldr     x3, =((1 << 0) | (1 << 2) | (1 << 12) | (1 << 19))   // M, C, I, WXN
    bic     x2, x2, x3
    msr     sctlr_el2, x2
    isb
    tlbi    alle2
    b       2f
1:  mrs     x2, sctlr_el1
    ldr     x3, =((1 << 0) | (1 << 2) | (1 << 12) | (1 << 19))
    bic     x2, x2, x3
    msr     sctlr_el1, x2
    isb
    tlbi    vmalle1
2:  dsb     sy
    isb
    ic      iallu
    dsb     sy
    isb
    mov     x0, xzr
    br      x16
.ltorg
.size croi_arch_enter_flat, . - croi_arch_enter_flat
