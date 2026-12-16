// [BM] Boot sizing (design/07 §4, spike S7): what the kernel's fixed structures cost for a memory
// map, a core count and a profile. Pure arithmetic over a map the platform supplies; no allocation.
// Each field's comment says whether its size comes from a TYPE (measured) or is an ESTIMATE (a
// design choice not yet written as a type), and the S7 report prints that beside every number.

public struct Region {
    public var base: UInt64
    public var length: UInt64
    public var node: Int
    public init(base: UInt64, length: UInt64, node: Int = 0) { self.base = base; self.length = length; self.node = node }
}

public protocol MemoryMap {
    var count: Int { get }
    func region(_ i: Int) -> Region
}

public enum Translation {
    case sv39, sv48, aarch64_48, amd64_4
    /// The direct map's window: it maps one span of physical addresses, from the lowest RAM
    /// address, linearly (so RAM that starts at 2 GiB still gets the whole window). 07 §4: Sv39's
    /// kernel half is 256 GiB, half of it for the direct map; the 48-bit forms have room for 64 TiB.
    public var directMapWindow: UInt64 { self == .sv39 ? 128 << 30 : 64 << 40 }
}

public struct Machine {
    public var cores: Int
    public var nodes: Int
    public var pageShift: Int          // 12 (4 KiB) or 14 (16 KiB)
    public var translation: Translation
    public init(cores: Int, nodes: Int = 1, pageShift: Int = 12, translation: Translation) {
        self.cores = cores; self.nodes = nodes; self.pageShift = pageShift; self.translation = translation
    }
}

public struct Budget {
    // --- clipping
    public var ramSeen: UInt64 = 0
    public var ramUsable: UInt64 = 0
    public var ramDropped: UInt64 = 0           // above the direct-map window: reported, left unused
    // --- the fixed cost, in bytes
    public var frameTable: UInt64 = 0           // Basis.type: MemoryLayout<Frame>.stride per frame
    public var frameTablePerNodeMax: UInt64 = 0
    public var sectionIndex: UInt64 = 0         // pfn -> table: 8 bytes per section of the address SPAN (holes cost this)
    public var arenas: UInt64 = 0               // Basis.type for the slot words (S2: 64 B); payloads excluded
    public var perCore: UInt64 = 0              // Basis.estimate
    public var directMapTables: UInt64 = 0      // Basis.type: computed from the page-table shape
    public var pairwise: UInt64 = 0             // 0 unless the profile injects a cores^2 table (the control)
    // Not counted (the S7 report says so, in the test, where Strings are allowed): the kernel
    // image, each kind's payload (only the 64-byte slot words), and the contiguous pool.

    public var fixed: UInt64 { frameTable + sectionIndex + arenas + perCore + directMapTables + pairwise }
}

public struct Profile {
    /// Object arenas: one per kind, `slots = ram / slotsPerRam` (07 §4: tens of KiB each at 1 GB,
    /// tens of MiB at 1 TB). 12 kinds in design/01.
    public var kinds = 12
    public var ramPerSlot: UInt64 = 2 << 20
    public var minSlots: UInt64 = 64
    public var slotBytes: UInt64 = 64              // SlotWord.size (spike S2)
    /// ESTIMATES (named, not types yet): boot stack, magazines (2 x 64 frame numbers), core block.
    public var coreStack: UInt64 = 16 << 10
    public var coreMagazines: UInt64 = 2 * 64 * 4
    public var coreBlock: UInt64 = 1 << 10
    public var sectionBytes: UInt64 = 128 << 20    // ESTIMATE: the unit of the pfn -> Frame index
    /// A per-pair table (an IPI mailbox per core pair, say): the positive control for invariant 2.
    public var pairwiseBytes: UInt64 = 0
    public init() {}
}

public enum Sizing {
    @inline(__always) static func up(_ x: UInt64, _ unit: UInt64) -> UInt64 { (x + unit - 1) / unit * unit }

    public static func budget<M: MemoryMap>(_ map: M, _ machine: Machine, _ profile: Profile = Profile()) -> Budget {
        var b = Budget()
        let page: UInt64 = 1 << UInt64(machine.pageShift)
        var lowest: UInt64 = ~0
        for i in 0..<map.count { let r = map.region(i); if r.length > 0 && r.base < lowest { lowest = r.base } }
        let window = machine.translation.directMapWindow
        let limit = lowest == ~0 ? 0 : (lowest &+ window < lowest ? ~0 : lowest + window)   // first address NOT mapped
        let frameBytes = UInt64(MemoryLayout<Frame>.stride)
        let fanout = page / 8                         // page-table entries per table frame
        var span: UInt64 = 0
        var gib1: UInt64 = 0, mib2Areas: UInt64 = 0, mib2: UInt64 = 0
        var lastArea: UInt64 = ~0
        var nodeTables = NodeTotals()

        for i in 0..<map.count {
            let r = map.region(i)
            b.ramSeen += r.length
            let start = up(r.base, page), end = (r.base + r.length) / page * page
            if end <= start { continue }
            let usableEnd = end < limit ? end : limit
            if start >= limit { b.ramDropped += end - start; continue }
            if usableEnd < end { b.ramDropped += end - usableEnd }
            let len = usableEnd - start
            b.ramUsable += len
            let frames = len / page
            let bytes = up(frames * frameBytes, page)
            b.frameTable += bytes
            nodeTables.add(r.node, bytes)
            if usableEnd > span { span = usableEnd }
            // the direct map: 1 GiB leaves where aligned and whole, 2 MiB leaves elsewhere
            var a = start
            while a < usableEnd {
                if a % (1 << 30) == 0 && usableEnd - a >= (1 << 30) { gib1 += 1; a += 1 << 30 }
                else {
                    let step: UInt64 = 2 << 20
                    mib2 += 1
                    let area = a >> 30
                    if area != lastArea { mib2Areas += 1; lastArea = area }
                    a += step
                }
            }
        }
        b.frameTablePerNodeMax = nodeTables.maxBytes
        b.sectionIndex = lowest == ~0 ? 0 : up(span - lowest, profile.sectionBytes) / profile.sectionBytes * 8
        // tables: one per 1 GiB area holding 2 MiB leaves; the entries of 1 GiB leaves and the area
        // pointers live in upper tables (`fanout` entries each); one root.
        let upperEntries = gib1 + mib2Areas
        let upperTables = (upperEntries + fanout - 1) / fanout
        b.directMapTables = (mib2Areas + upperTables + 1) * page

        let slots = max(profile.minSlots, b.ramUsable / profile.ramPerSlot)
        b.arenas = UInt64(profile.kinds) * slots * profile.slotBytes
        b.perCore = UInt64(machine.cores) * (profile.coreStack + profile.coreMagazines + profile.coreBlock)
        b.pairwise = UInt64(machine.cores) * UInt64(machine.cores) * profile.pairwiseBytes
        return b
    }
}

/// Per-node totals without an array (BM). Nodes 0-7 are exact; nodes above 7 are lumped into one
/// total, which overstates the per-node maximum (the S7 maps use at most 8).
struct NodeTotals {
    var n0: UInt64 = 0, n1: UInt64 = 0, n2: UInt64 = 0, n3: UInt64 = 0
    var n4: UInt64 = 0, n5: UInt64 = 0, n6: UInt64 = 0, n7: UInt64 = 0, rest: UInt64 = 0
    mutating func add(_ node: Int, _ bytes: UInt64) {
        switch node {
        case 0: n0 += bytes
        case 1: n1 += bytes
        case 2: n2 += bytes
        case 3: n3 += bytes
        case 4: n4 += bytes
        case 5: n5 += bytes
        case 6: n6 += bytes
        case 7: n7 += bytes
        default: rest += bytes
        }
    }
    var maxBytes: UInt64 { max(max(max(n0, n1), max(n2, n3)), max(max(n4, n5), max(n6, max(n7, rest)))) }
}
