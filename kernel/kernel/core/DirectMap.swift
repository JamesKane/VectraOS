// [BM] The direct map (Athanor design 07 §4): RAM, and the devices the kernel drives itself, mapped at their own addresses in the
// kernel's page tables. A range is mapped exactly, in the largest leaves that fit: 1 GiB, 2 MiB, and 4 KiB at its edges, so what the
// loader did not call free (firmware's memory, a carve-out, a hole) is not mapped by its neighbour's leaf, and no free page is lost to rounding.
//
// Every page has one memory type. A leaf that is there already is kept when it is the same mapping; one of the other type (a boot table's
// device block that RAM shares) is replaced by RAM's, never RAM by a device's, and a leaf larger than the range is first split into a table of leaves like it. A replaced or
// split leaf is broken before the new entry is made: cleared, and its translations dropped. That is safe only while nothing uses the
// addresses and no other core has the tables, so the boot core maps every range before it starts the others (`FrameTable.mapRanges`); a
// call later finds its range mapped and changes nothing.
//
// The walk is one for both architectures, whose tables have the same shape here (512 entries, three levels, from the 1 GiB one down);
// `MapFormat` holds what differs. Tests: kernel/tests/DirectMapTests.swift, on both formats.

/// How an entry of a machine's page tables says what the direct map needs said.
struct MapFormat {
    var addressMask: UInt64
    /// Bits of an entry that names a table.
    var table: UInt64
    /// An entry above the last level is a leaf when `entry & leafMask == leafValue`.
    var leafMask: UInt64, leafValue: UInt64
    /// A leaf's own bits at the 1 GiB and 2 MiB levels, and at the 4 KiB level.
    var blockBits: UInt64, pageBits: UInt64
    /// What every leaf carries: present, accessed, never executable.
    var attributes: UInt64
    /// The memory type's bits: which they are, and their values.
    var typeMask: UInt64, normal: UInt64, device: UInt64
    /// `entry & accessMask`, of a leaf the kernel may write and of one it may only read.
    var accessMask: UInt64, readWrite: UInt64, readOnly: UInt64

    /// 4 KiB granule. MAIR (start.S): attribute 0 is device, 1 normal write-back. Normal memory is inner-shareable, a device outer.
    static var aarch64: MapFormat {
        MapFormat(addressMask: 0x0000_ffff_ffff_f000, table: 3, leafMask: 2, leafValue: 0, blockBits: 0, pageBits: 2,
                  attributes: 1 | 1 << 10 | 1 << 53 | 1 << 54, typeMask: 7 << 2 | 3 << 8, normal: 1 << 2 | 3 << 8, device: 2 << 8,
                  accessMask: 1 << 7, readWrite: 0, readOnly: 1 << 7)
    }
    /// The type is PWT and PCD: write-back, or uncached (the PAT as reset leaves it).
    static var x86: MapFormat {
        MapFormat(addressMask: 0x000f_ffff_ffff_f000, table: 3, leafMask: 0x80, leafValue: 0x80, blockBits: 0x80, pageBits: 0,
                  attributes: 1 | 1 << 63, typeMask: 0x18, normal: 0, device: 0x18, accessMask: 2, readWrite: 2, readOnly: 0)
    }
}

enum DirectMap {
    enum Kind { case ram(writable: Bool), device }

    /// The tables of one machine: the level whose entries are 1 GiB, and `poolPages` pages at `pool` for the tables below it.
    struct Tables {
        var root: UInt64
        var pool: UInt64, poolPages: UInt64
        var format: MapFormat
        var used: UInt64 = 0
        /// Leaves that were replaced or split, each broken first.
        var broken: UInt64 = 0
    }

    /// Maps `[base, base + size)`, page aligned and below 512 GiB. False: it is not all mapped (no page left for a table, or an entry that is
    /// not at its own address, which is left as it is).
    static func map(_ t: inout Tables, _ base: UInt64, _ size: UInt64, _ kind: Kind) -> Bool {
        guard size > 0, (base | size) & 4095 == 0, base + size > base, base + size <= 512 << 30 else { return false }
        let ok = level(&t, t.root, 0, shift: 30, base, base + size, kind)
        Crucible.dropTranslations()                                       // the new entries are visible before the caller uses them
        return ok
    }

    /// The entries of one table (whose first maps `first`) that `[from, to)` touches.
    private static func level(_ t: inout Tables, _ table: UInt64, _ first: UInt64, shift: UInt64, _ from: UInt64, _ to: UInt64, _ kind: Kind) -> Bool {
        let f = t.format, span: UInt64 = 1 << shift
        var at = max(from, first) & ~(span - 1)
        while at < to {
            let slot = table + ((at - first) >> shift) * 8, start = at
            at += span
            let a = max(from, start), b = min(to, start + span), whole = b - a == span
            var entry = Crucible.readWord(slot)
            if entry & 1 != 0, shift == 12 || entry & f.leafMask == f.leafValue {
                guard entry & f.addressMask == start else { return false }
                if enough(entry, kind, f) { continue }
                if case .device = kind { return false }                      // over RAM (or a mapping that may only be read): never
                breakEntry(&t, slot)
                if !whole {                                                  // the same leaf, in pieces: the part outside the range stays what it was
                    guard let below = newTable(&t) else { Crucible.writeWord(slot, entry); return false }
                    var i: UInt64 = 0
                    let kept = entry & ~f.addressMask & ~(f.blockBits | f.pageBits)
                    while i < 512 { Crucible.writeWord(below + i * 8, (start + i << (shift - 9)) | kept | (shift == 21 ? f.pageBits : f.blockBits)); i += 1 }
                    entry = below | f.table
                    Crucible.writeWord(slot, entry)
                } else { entry = 0 }
            }
            if entry & 1 == 0 {
                if whole { Crucible.writeWord(slot, leaf(start, shift, kind, f)); continue }
                guard let below = newTable(&t) else { return false }
                entry = below | f.table
                Crucible.writeWord(slot, entry)
            }
            guard level(&t, entry & f.addressMask, start, shift: shift - 9, a, b, kind) else { return false }
        }
        return true
    }

    private static func leaf(_ pa: UInt64, _ shift: UInt64, _ kind: Kind, _ f: MapFormat) -> UInt64 {
        let e = pa | f.attributes | (shift == 12 ? f.pageBits : f.blockBits)
        switch kind {
        case .ram(let writable): return e | f.normal | (writable ? f.readWrite : f.readOnly)
        case .device: return e | f.device | f.readWrite
        }
    }

    /// Whether a leaf that is there serves: the same type, and writable where that is asked (more than asked is enough).
    private static func enough(_ entry: UInt64, _ kind: Kind, _ f: MapFormat) -> Bool {
        let canWrite = entry & f.accessMask == f.readWrite
        switch kind {
        case .ram(let writable): return entry & f.typeMask == f.normal && (canWrite || !writable)
        case .device: return entry & f.typeMask == f.device && canWrite
        }
    }

    private static func breakEntry(_ t: inout Tables, _ slot: UInt64) {
        Crucible.writeWord(slot, 0)
        Crucible.dropTranslations()
        t.broken += 1
    }

    private static func newTable(_ t: inout Tables) -> UInt64? {
        guard t.used < t.poolPages else { return nil }
        let page = t.pool + t.used * 4096
        t.used += 1
        Crucible.zeroPage(page)
        return page
    }
}
