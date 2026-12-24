// [BM] The panic record: when the kernel panics it keeps the console's last lines (the system log's tail, which holds the panic's own message) in one page
// of RAM that nothing else uses and that no boot clears; the next boot finds it, says `athanor: THE PREVIOUS BOOT PANICKED:` and prints it, and clears it.
// With `athanor.panic.reset=1` on the command line the panic then resets the machine (firmware's SYSTEM_RESET) instead of halting or turning it off, so
// the machine comes back by itself. The record is checked by a 64-bit FNV-1a over its text and written with its magic last. Each write and
// each clear is cleaned to the point of coherency (`Crucible.cleanToMemory`: arm64 `dc cvac` and `dsb sy`, amd64 `clflush` and `mfence`), since a
// reset may drop dirty cache lines unwritten; QEMU keeps no caches, so only a board shows the difference.
// Layout (bytes): 0 magic, 8 length of the text, 16 checksum, 24 the time (ns), 32 the core, 64 the text.

import KernelC

/// ` kernel at A, linked at B`: what to take from a kernel address in a report, and add, to find it among the kernel's symbols.
func putKernelPlace() { putsRaw(" kernel at "); putHexRaw(Crucible.ramBase); putsRaw(", linked at "); putHexRaw(arch_link_base()) }

enum PanicRecord {
    static var address: UInt64 { Crucible.ramBase + 0x007f_0000 }
    static let magic: UInt64 = 0x4154_4850_414e_4943                  // "CINAPHTA": ATHANOR PANIC, in memory order
    static let textOffset: UInt64 = 64
    static let capacity: UInt64 = 4096 - textOffset

    static func checksum(_ at: UInt64, _ count: UInt64) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325, i: UInt64 = 0
        while i < count {
            let w = Crucible.readWord(at + (i & ~7))
            h = (h ^ ((w >> ((i & 7) * 8)) & 0xff)) &* 0x100_0000_01b3
            i += 1
        }
        return h
    }

    /// Writes the record: the tail of the system log that fits.
    static func write() {
        guard logOn else { return }
        // The records from the newest back until the text would not fit, then copied oldest first.
        var first = logTail, bytes: UInt64 = 0
        while first > 0, logTail - first < Log.slotCount {
            let slot = Log.frame(Log.slotsOffset + ((first - 1) & (Log.slotCount - 1)) * Log.slotSize)
            let length = (Crucible.readWord(slot + 16) >> 16) & 0xff
            if bytes + length > capacity { break }
            bytes += length; first -= 1
        }
        var out: UInt64 = 0, n = first
        while n < logTail {
            let slot = Log.frame(Log.slotsOffset + (n & (Log.slotCount - 1)) * Log.slotSize)
            let length = (Crucible.readWord(slot + 16) >> 16) & 0xff
            var b: UInt64 = 0
            while b < length, out < capacity {
                let w = Crucible.readWord(slot + 24 + (b & ~7))
                let byte = (w >> ((b & 7) * 8)) & 0xff
                let at = address + textOffset + out
                let old = Crucible.readWord(at & ~7)
                let shift = (at & 7) * 8
                Crucible.writeWord(at & ~7, (old & ~(0xff << shift)) | byte << shift)
                out += 1; b += 1
            }
            n += 1
        }
        Crucible.writeWord(address, 0)
        Crucible.writeWord(address + 8, out)
        Crucible.writeWord(address + 16, checksum(address + textOffset, out))
        Crucible.writeWord(address + 24, Crucible.nanoseconds())
        Crucible.writeWord(address + 32, UInt64(Crucible.currentCore))
        Crucible.writeWord(address, magic)
        Crucible.cleanToMemory(address, textOffset + out)                 // to RAM: a reset may drop the caches unwritten (a board's does)
    }

    /// At boot: a record a panic left is printed and cleared. `true` if there was one.
    static func report() -> Bool {
        guard Crucible.readWord(address) == magic else { return false }
        let length = Crucible.readWord(address + 8)
        guard length <= capacity, Crucible.readWord(address + 16) == checksum(address + textOffset, length) else {
            console { putsRaw("athanor: a panic record is there but damaged; cleared\n") }
            Crucible.writeWord(address, 0)
            Crucible.cleanToMemory(address, 8)
            return false
        }
        console {
            putsRaw("athanor: THE PREVIOUS BOOT PANICKED: core "); putDecRaw(Crucible.readWord(address + 32)); putsRaw(" at "); putDecRaw(Crucible.readWord(address + 24) / 1_000_000)
            putsRaw(" ms, last "); putDecRaw(length); putsRaw(" bytes of its log:\n")
        }
        var i: UInt64 = 0
        var lineStart = true
        while i < length {
            let w = Crucible.readWord(address + textOffset + (i & ~7))
            let c = UInt8(truncatingIfNeeded: w >> ((i & 7) * 8))
            console {
                if lineStart { putsRaw("athanor: previous: ") }
                putc(c)
            }
            lineStart = c == 10
            i += 1
        }
        if !lineStart { console { putsRaw("\n") } }
        Crucible.writeWord(address, 0)
        Crucible.cleanToMemory(address, 8)                               // cleared in RAM too, or a reset before the line is written back tells it again
        return true
    }

    /// What a panic ends with: the record, and the reset when the command line asks for it.
    static func end() {
        write()
        if panicResets { _ = Crucible.firmware(1, 0, 0) }
    }
}

nonisolated(unsafe) var panicResets = false
nonisolated(unsafe) var previousPanicked = false

/// Early in the boot, once the console and the log run: reads `athanor.panic.reset=1` and reports a record the last boot left.
func panicRecordBoot() {
    panicResets = commandLineNumber("athanor.panic.reset=") == 1
    previousPanicked = PanicRecord.report()
}
