// [BM] Which GIC ITS DeviceID a PCI function's messages carry (arm64): the loader's reading of the IORT (lib/acpi's `Iort`), handoff
// words 46 (the mapping table's address, 0: none) and 47 (its entries). An entry is four words: segment | single << 32 | reaches << 33,
// input base | last << 32 (ids input base through input base + last), output base | the group's first ITS id << 32, and 0. `reaches`: the
// run's ITS group lists the ITS the kernel drives (the MADT's first). Portable: it reads memory only through `Crucible`; the host's tests
// build tables by hand.
enum MessageIds {
    /// Entries the loader may write: one 4 KiB page at Crucible.ramBase + 0x7f000 (include/handoff.h).
    static let maxEntries: UInt64 = 128

    /// The mapping table's entries (0: no IORT, or no root complex in it).
    static var entries: UInt64 { Handoff.isPresent && Handoff.word(46) != 0 ? min(Handoff.word(47), maxEntries) : 0 }
    static var fromIort: Bool { entries != 0 }

    /// The DeviceID for `requester` (the PCI segment in bits 16 to 31, bus << 8 | device << 3 | function below), or nil when the IORT maps
    /// it to no ITS, or to one the kernel does not drive. A run that covers it wins over a single mapping; the first in table order wins.
    /// Without an IORT the DeviceID is the requester id as given.
    static func deviceId(_ requester: UInt64) -> UInt64? {
        let n = entries
        guard n != 0 else { return requester }
        let table = Handoff.word(46), segment = requester >> 16, id = requester & 0xffff
        var single: UInt64? = nil
        var i: UInt64 = 0
        while i < n {
            let w0 = Crucible.readWord(table + i * 32), w1 = Crucible.readWord(table + i * 32 + 8), w2 = Crucible.readWord(table + i * 32 + 16)
            i += 1
            guard w0 & 0xffff_ffff == segment else { continue }
            let reaches = w0 >> 33 & 1 != 0, out = w2 & 0xffff_ffff
            if w0 >> 32 & 1 != 0 {
                if single == nil { single = reaches ? out : UInt64.max }
                continue
            }
            let base = w1 & 0xffff_ffff, last = w1 >> 32
            guard id >= base, id - base <= last else { continue }
            return reaches ? out + (id - base) : nil
        }
        guard let s = single, s != UInt64.max else { return nil }
        return s
    }
}
