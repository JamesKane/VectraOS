// [BM] What a loader's handoff says (include/handoff.h): its words, and a summary of the memory words 10 to 15 describe,
// checked against the kernel's own layout. Portable: it reads memory only through `Crucible`, and prints nothing.
// The harness prints the summary; the host's tests build handoffs by hand and read them back.

enum Handoff {
    static let magic: UInt64 = 0x3152_4f4e_4854_4100
    /// The handoff's words sit 0x10000 above RAM's start (the loader's choice, include/handoff.h; slice 2 passes it instead).
    static var base: UInt64 { Crucible.ramBase + 0x1_0000 }

    static func word(_ index: UInt64) -> UInt64 { Crucible.readWord(base + index * 8) }
    static var isPresent: Bool { word(0) == magic }

    static let rangeFree: UInt64 = 1
    static let rangeKernel: UInt64 = 9
    static let rangeBootfs: UInt64 = 11
    /// The kernel's own layout is the 8 MiB from RAM's start (include/handoff.h says what is where): the loader marks it `rangeKernel`, and nothing
    /// free may overlap it. The loader (`athanorLayout`) and the boot tables (start.S, LAYOUT_BYTES) have the same number.
    static let layoutBytes: UInt64 = 0x80_0000
    static let cmdlineLimit: UInt64 = 4096
}

/// What words 10 to 15 describe, as the kernel read them.
struct HandoffSummary {
    var freeBytes: UInt64 = 0
    var freeRanges: UInt64 = 0
    var tableCount: UInt64 = 0
    /// The table is sorted, the kernel's layout is covered by `rangeKernel` ranges, and nothing free overlaps it.
    var layoutAgrees = false
    var bootfs: UInt64 = 0
    var bootfsSize: UInt64 = 0
    /// bootfs lies inside one `rangeBootfs` range of the table.
    var bootfsRanged = false
    /// bootfs's first 32 bits, and the wrapping sum of all its aligned 8-byte words.
    var bootfsHead: UInt64 = 0
    var bootfsSum: UInt64 = 0
    var rsdp: UInt64 = 0
    var cmdline: UInt64 = 0
    var cmdlineLength: UInt64 = 0

    var hasBootfs: Bool { bootfs != 0 && bootfsSize >= 8 }

    /// Reads the handoff. `nil` without one (the kernel started by QEMU's -kernel).
    static func read() -> HandoffSummary? {
        guard Handoff.isPresent else { return nil }
        var s = HandoffSummary()
        s.bootfs = Handoff.word(10); s.bootfsSize = Handoff.word(11)
        let table = Handoff.word(12)
        s.tableCount = Handoff.word(13)
        s.rsdp = Handoff.word(14); s.cmdline = Handoff.word(15)
        let ramBase = Crucible.ramBase
        let layoutEnd = ramBase + Handoff.layoutBytes
        var kernelCovered: UInt64 = 0, freeInLayout: UInt64 = 0, previousEnd: UInt64 = 0
        var ordered = true
        var i: UInt64 = 0
        while i < s.tableCount {
            let entry = table + i * 24
            let base = Crucible.readWord(entry), size = Crucible.readWord(entry + 8)
            let type = Crucible.readWord(entry + 16) & 0xffff_ffff
            if base < previousEnd { ordered = false }
            previousEnd = base + size
            let lo = max(base, ramBase), hi = min(base + size, layoutEnd)
            let overlap = hi > lo ? hi - lo : 0
            if type == Handoff.rangeFree { s.freeBytes += size; s.freeRanges += 1; freeInLayout += overlap }
            if type == Handoff.rangeKernel { kernelCovered += overlap }
            if type == Handoff.rangeBootfs, s.bootfs != 0, s.bootfs >= base, s.bootfs + s.bootfsSize <= base + size {
                s.bootfsRanged = true
            }
            i += 1
        }
        s.layoutAgrees = ordered && freeInLayout == 0 && kernelCovered == Handoff.layoutBytes
        if s.hasBootfs {
            s.bootfsHead = Crucible.readWord(s.bootfs) & 0xffff_ffff
            var at = s.bootfs
            while at + 8 <= s.bootfs + s.bootfsSize { s.bootfsSum = s.bootfsSum &+ Crucible.readWord(at); at += 8 }
        }
        while s.cmdline != 0, s.cmdlineLength < Handoff.cmdlineLimit, byte(s.cmdline + s.cmdlineLength) != 0 { s.cmdlineLength += 1 }
        return s
    }

    /// One byte of the command line (a string, not words).
    static func byte(_ address: UInt64) -> UInt8 {
        UInt8(truncatingIfNeeded: Crucible.readWord(address & ~7) >> ((address & 7) * 8))
    }
}

extension Handoff {
    /// The loader's range table (words 12 and 13): entry `i` is { base, size, type }.
    static var rangeCount: UInt64 { word(13) }
    static func range(_ i: UInt64) -> (base: UInt64, size: UInt64, type: UInt64) {
        let at = word(12) + i * 24
        return (Crucible.readWord(at), Crucible.readWord(at + 8), Crucible.readWord(at + 16) & 0xffff_ffff)
    }
}
