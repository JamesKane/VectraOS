// [BM] The console: the PL011 on QEMU virt, locked so lines from different cores do not mix.
// The lock is lib/object's `NativeWorld.lock`: the code that S2 checked is the code that runs.
import KernelC

nonisolated(unsafe) var consoleLockWord: UInt64 = 0
#if arch(x86_64)
nonisolated(unsafe) var uartBase: UInt64 = 0x3f8             // COM1's port; the handoff's word 1

func putc(_ c: UInt8) {
    logPut(c)
    var spin = 0
    while arch_inb(UInt16(truncatingIfNeeded: uartBase + 5)) & 0x20 == 0 && spin < 2_000_000 { spin += 1 }     // line status: transmit holding register empty
    arch_outb(UInt16(truncatingIfNeeded: uartBase), c)
}
#else
nonisolated(unsafe) var uartBase: UInt64 = 0x0900_0000       // QEMU virt's; the handoff's on a board

func putc(_ c: UInt8) {
    logPut(c)
    // The SBSA UART subset only (the baud rate is firmware's: nothing here reprograms it): wait while FR.TXFF, bounded.
    var spin = 0
    while arch_mmio_read32(uartBase + 0x18) & 0x20 != 0 && spin < 2_000_000 { spin += 1 }
    arch_mmio_write32(uartBase, UInt32(c))
}
#endif

func putsRaw(_ s: StaticString) {
    var i = 0
    while i < s.utf8CodeUnitCount { putc(unsafe s.utf8Start[i]); i += 1 }
}

func putDecRaw(_ v: UInt64) {
    var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                 UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
        (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    var n = 0, x = v
    withUnsafeMutableBytes(of: &digits) { b in
        repeat { unsafe b[n] = UInt8(truncatingIfNeeded: x % 10) + 48; x /= 10; n += 1 } while x != 0
        while n > 0 { n -= 1; putc(unsafe b[n]) }
    }
}

func putHexRaw(_ v: UInt64) {
    putsRaw("0x")
    var shift: UInt64 = 60
    while true {
        let d = UInt8(truncatingIfNeeded: (v >> shift) & 0xf)
        putc(d < 10 ? 48 + d : 87 + d)
        if shift == 0 { break }
        shift -= 4
    }
}

/// Runs `body` holding the console lock: one line per call, whole.
func console(_ body: () -> Void) {
    withUnsafeMutablePointer(to: &consoleLockWord) { p in
        unsafe NativeWorld.lock(UnsafeMutableRawPointer(p))
        body()
        unsafe NativeWorld.unlock(UnsafeMutableRawPointer(p))
    }
}
