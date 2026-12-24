// [BM] What differs between machines: where RAM is (the build's, `-D BOARD`), and what a loader says about the rest
// (the handoff words of include/handoff.h, at ramBase + 0x10000). Without a handoff (QEMU -kernel) the platform is
// QEMU virt's.
import KernelC

// RAM's start and the handoff's words are the core's (core/Handoff.swift), through the Crucible (crucible/arm64).
var ramBase: UInt64 { Crucible.ramBase }
func loaderWord(_ i: UInt64) -> UInt64 { Handoff.word(i) }
func hasLoader() -> Bool { Handoff.isPresent }
func coreCount() -> UInt64 { hasLoader() ? min(loaderWord(3), UInt64(maxCores)) : UInt64(maxCores) }
func mpidrOf(_ core: UInt64) -> UInt64 { hasLoader() ? loaderWord(16 + core) : core }

/// Whether the loader armed an SBSA watchdog (handoff word 5, its WOR).
func watchdogArmed() -> Bool { hasLoader() && loaderWord(5) != 0 }

/// Refreshes the SBSA watchdog the loader armed (handoff words 4 and 5), by rewriting WOR: the Sky1's refresh frame does
/// not refresh. Called by core 0 once a second while every other core takes its ticks (core/Watchdog.swift).
func kickWatchdog() {
    guard hasLoader() else { return }
    let wor = loaderWord(5)
    if wor != 0 { arch_mmio_write32(loaderWord(4) + 8, UInt32(truncatingIfNeeded: wor)) }
}
