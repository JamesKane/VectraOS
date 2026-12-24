// [BM] The ECAM guard (design 05 §2): a window never reaches a PCI bus the firmware's ECAM does not decode. A configuration read of such a bus
// may never complete: on the CIX Sky1 a read of bus 0, below the MCFG's first allocation at that base, stalls its core with no fault until the
// SBSA watchdog resets the board. The loader copies the MCFG's allocations into the handoff (include/handoff.h, words 48 and 49): two words
// each, the base, and segment | start bus << 16 | end bus << 24. A base's configuration space is [base, base + (top + 1) << 20), `top` the
// highest bus any allocation at that base decodes; a window that touches it must touch only buses some allocation at that base decodes.
// Past `top` the space is not configuration space (on PCs other devices sit right after a 64-bus ECAM), so it is not guarded.

enum Ecam {
    /// The most allocations the loader copies.
    static let maxAllocations: UInt64 = 64

    /// The loader's allocations: how many, and allocation `i` as (base, start bus, end bus).
    static var count: UInt64 { Handoff.isPresent ? min(Handoff.word(49), maxAllocations) : 0 }
    static func allocation(_ i: UInt64) -> (base: UInt64, start: UInt64, end: UInt64) {
        let at = Handoff.word(48) + i * 16
        let w = Crucible.readWord(at + 8)
        return (Crucible.readWord(at), w >> 16 & 0xff, w >> 24 & 0xff)
    }

    /// Whether a window on `[base, base + length)` would reach a bus no allocation decodes.
    static func refuses(_ base: UInt64, _ length: UInt64) -> Bool {
        let n = count
        guard n > 0, Handoff.word(48) != 0 else { return false }
        return refuses(base, length, count: n, allocation)
    }

    /// The check itself, over `count` allocations that `entry` gives (the host tests give their own). Bounded: each base is looked at once,
    /// at most 256 buses of it, each against the allocations.
    static func refuses(_ base: UInt64, _ length: UInt64, count: UInt64, _ entry: (UInt64) -> (base: UInt64, start: UInt64, end: UInt64)) -> Bool {
        let end = base &+ length
        guard length > 0, end > base else { return length > 0 }
        var i: UInt64 = 0
        while i < count {
            let a = entry(i)
            var seen = false, top: UInt64 = 0, j: UInt64 = 0
            while j < count {
                let b = entry(j)
                if b.base == a.base, b.start <= b.end {
                    if j < i { seen = true; break }                                                    // this base was looked at already
                    top = max(top, b.end)
                }
                j += 1
            }
            let hi = a.base &+ ((top + 1) << 20)
            if !seen, a.start <= a.end, hi > a.base, base < hi, end > a.base {
                let first = (max(base, a.base) - a.base) >> 20, last = (min(end, hi) - 1 - a.base) >> 20
                var bus = first
                while bus <= last {
                    if !decodes(a.base, bus, count: count, entry) { return true }
                    bus += 1
                }
            }
            i += 1
        }
        return false
    }

    private static func decodes(_ base: UInt64, _ bus: UInt64, count: UInt64, _ entry: (UInt64) -> (base: UInt64, start: UInt64, end: UInt64)) -> Bool {
        var j: UInt64 = 0
        while j < count {
            let b = entry(j)
            if b.base == base, bus >= b.start, bus <= b.end { return true }
            j += 1
        }
        return false
    }
}
