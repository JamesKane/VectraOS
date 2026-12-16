// [BM] What differs between machines: where RAM is (the build's, `-D BOARD`), and what a loader says about the rest
// (the handoff words of include/handoff.h, at ramBase + 0x10000). Without a handoff (QEMU -kernel) the platform is
// QEMU virt's.
import KernelC

#if BOARD
let ramBase: UInt64 = 0x1_0000_0000     // the board's RAM below 4 GiB is firmware's and a hole; this is conventional memory
#else
let ramBase: UInt64 = 0x4000_0000
#endif
let loaderBase: UInt64 = ramBase + 0x1_0000
let loaderMagic: UInt64 = 0x3152_4f4e_4854_4100

func loaderWord(_ i: UInt64) -> UInt64 { rd(loaderBase + i * 8) }
func hasLoader() -> Bool { loaderWord(0) == loaderMagic }
func coreCount() -> UInt64 { hasLoader() ? min(loaderWord(3), UInt64(maxCores)) : UInt64(maxCores) }
func mpidrOf(_ core: UInt64) -> UInt64 { hasLoader() ? loaderWord(16 + core) : core }

/// Zeroed RAM is QEMU's gift, not a board's: clear what the kernel keeps its state in (every field is a word that starts at 0).
func zeroKernelMemory() {
    func zero(_ base: UInt64, _ bytes: UInt64) {
        var a = base
        while a < base + bytes { arch_zero_page(a); a += 4096 }
    }
    zero(kdata, 0x20000)
    zero(tablesBase, 64 * 16384)
    zero(countsBase, 131072 * 8)
    zero(benchBase, 0x10000)
}

/// Refreshes the SBSA watchdog the loader armed (handoff words 4 and 5), by rewriting WOR: the Sky1's refresh frame does
/// not refresh. Called once per run by the boot core; a hang anywhere else lets it reset the board into its firmware.
func kickWatchdog() {
    guard hasLoader() else { return }
    let wor = loaderWord(5)
    if wor != 0 { arch_mmio_write32(loaderWord(4) + 8, UInt32(truncatingIfNeeded: wor)) }
}

/// ns x 10 per call for `ticks` counter ticks over `calls` calls, without the 64-bit overflow of `ticks * 1e10`: a batch
/// of a second is 1e9 ticks at the board's 1 GHz counter (it was 2.4e7 under QEMU, which hid this: a contended 12-core
/// batch trapped on the board). Exact to the tick: the quotient and the remainder are scaled apart.
func tenthsNs(_ ticks: UInt64, calls: UInt64, freq: UInt64) -> UInt64 {
    let q = ticks / calls, r = ticks % calls
    return (q * 10_000_000_000 + r * 10_000_000_000 / calls) / freq
}
