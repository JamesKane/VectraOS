// [BM] The arm64 Crucible, as far as the core uses it today (core/CrucibleSurface.swift). Memory is mapped one to one,
// so a physical address is read through a pointer. The harness files beside it (kernel/src) still call the arch_*
// functions directly: each moves behind this enum in the slice that rewrites it.
import KernelC

enum Crucible: CrucibleSurface {
    #if BOARD
    static var ramBase: UInt64 { 0x1_0000_0000 }   // the board's RAM below 4 GiB is firmware's and a hole; this is conventional memory
    #else
    static var ramBase: UInt64 { 0x4000_0000 }
    #endif

    @inline(__always) static func readWord(_ address: UInt64) -> UInt64 {
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee
    }
}
