/// Arm's IO remapping table (IORT, DEN 0049 rev E) read for one question: which GIC ITS DeviceID a PCI requester id
/// reaches. A root complex node (type 2) maps ranges of its segment's requester ids, each to an ITS group (type 0), or to an
/// SMMU (types 3 and 4) whose own mappings carry the stream ids on to an ITS group. The SMMU is passed through without being
/// programmed: its input ids (the root complex's output) go to the ITS as its mappings say. Mappings deeper than that, or
/// to anything else, are counted as dropped.
///
/// The table is firmware's, so it is input: every node, mapping array and reference is checked against the table's length,
/// a reference must name a node in the node list, and the walks stop at `Iort.maxNodes` nodes, `Iort.maxMappings`
/// mappings a node and `Iort.maxIts` ITS ids a group. The loader runs it (it has no heap; this allocates nothing). The
/// ACPI bus driver's IORT (drivers/bus/acpi) answers a different question, which SMMU stream ids a device has, with arrays.

/// One run of requester ids and the DeviceIDs they reach: ids `inputBase` through `inputBase + last` of PCI segment
/// `segment` reach `outputBase` onward (a single mapping: every id of the segment reaches `outputBase` alone).
public struct IortMapping: Equatable {
    public var segment: UInt32
    public var inputBase: UInt32
    /// The table's "number of IDs": one less than the ids in the run.
    public var last: UInt32
    public var outputBase: UInt32
    /// The first ITS id of the group the run reaches.
    public var its: UInt32
    /// The group lists the ITS asked about.
    public var reaches: Bool
    public var single: Bool

    public init(segment: UInt32, inputBase: UInt32, last: UInt32, outputBase: UInt32, its: UInt32, reaches: Bool, single: Bool) {
        self.segment = segment; self.inputBase = inputBase; self.last = last; self.outputBase = outputBase
        self.its = its; self.reaches = reaches; self.single = single
    }
}

/// What a walk found.
public struct IortSummary: Equatable {
    /// The header was sane: a signature of IORT and a node array inside the table.
    public var valid = false
    public var rootComplexes = 0
    public var mappings = 0
    /// Root complex mappings (or the SMMU mappings behind them) that reached no ITS group, or were malformed.
    public var dropped = 0
    /// The sink refused a mapping (it was full): the walk stopped there.
    public var full = false
    public init() {}
}

public enum Iort {
    public static let maxNodes = 256, maxMappings = 256, maxIts = 64
    static let header = 48, mappingBytes = 20

    /// Every root complex mapping that reaches an ITS group, in table order, to `each`; `its` is the ITS id (the MADT's GIC ITS
    /// entry's) whose groups count as `reaches`. `each` answering false stops the walk.
    public static func rootComplexMappings(_ table: RawSpan, its: UInt32, _ each: (IortMapping) -> Bool) -> IortSummary {
        var s = IortSummary()
        let length = min(Int(le(table, 4, 4) ?? 0), table.byteCount)
        guard length >= header, le(table, 0, 4) == 0x5452_4f49 else { return s }                  // "IORT"
        let t = table.extracting(0..<length)
        let count = min(Int(le(t, 36, 4)!), maxNodes), first = Int(le(t, 40, 4)!)
        guard first >= header, first < length else { return s }
        s.valid = true
        var at = first, n = 0
        while n < count, let size = nodeLength(t, at) {
            n += 1
            defer { at += size }
            guard le(t, at, 1) == 2, size >= 32 else { continue }                                   // a root complex
            s.rootComplexes += 1
            let segment = UInt32(le(t, at + 28, 4)!)
            guard let (mapCount, array) = mappingArray(t, at, size) else { s.dropped += 1; continue }
            var m = 0
            while m < mapCount {
                let e = array + m * mappingBytes
                m += 1
                let inBase = le(t, e, 4)!, last = le(t, e + 4, 4)!, out = le(t, e + 8, 4)!
                let single = le(t, e + 16, 4)! & 1 != 0
                guard let target = node(t, first: first, count: count, Int(le(t, e + 12, 4)!)) else { s.dropped += 1; continue }
                switch le(t, target, 1)! {
                case 0:
                    guard out + (single ? 0 : last) <= 0xffff_ffff, let g = group(t, target, its) else { s.dropped += 1; continue }
                    guard emit(&s, each, IortMapping(segment: segment, inputBase: UInt32(inBase), last: single ? 0 : UInt32(last),
                                                       outputBase: UInt32(out), its: g.first, reaches: g.reaches, single: single)) else { return s }
                case 3, 4:
                    let found = throughSmmu(t, first: first, count: count, smmu: target, its: its, segment: segment,
                                            inBase: inBase, last: single ? 0 : last, out: out, single: single, &s, each)
                    if s.full { return s }
                    if !found { s.dropped += 1 }
                default:
                    s.dropped += 1
                }
            }
        }
        return s
    }

    /// The SMMU's mappings that take part of `out ... out + last` to an ITS group, each emitted as the root complex's run that
    /// reaches it. An SMMUv3's own mapping (its DeviceID mapping index, for its own interrupts) and single mappings are not
    /// requester ids and are skipped. True if any run was emitted.
    static func throughSmmu(_ t: RawSpan, first: Int, count: Int, smmu: Int, its: UInt32, segment: UInt32, inBase: UInt64, last: UInt64,
                            out: UInt64, single: Bool, _ s: inout IortSummary, _ each: (IortMapping) -> Bool) -> Bool {
        let size = nodeLength(t, smmu)!
        guard let (mapCount, array) = mappingArray(t, smmu, size) else { return false }
        var own = -1
        if le(t, smmu, 1) == 4, size >= 68 {
            var allWired = true, g = 44                                       // event, PRI, GERR and sync GSIVs: all wired, no own mapping
            while g <= 56 { if le(t, smmu + g, 4) == 0 { allWired = false }; g += 4 }
            if !allWired { own = Int(le(t, smmu + 64, 4)!) }
        }
        var any = false, m = 0
        while m < mapCount {
            let e = array + m * mappingBytes
            defer { m += 1 }
            guard m != own, le(t, e + 16, 4)! & 1 == 0 else { continue }
            let sIn = le(t, e, 4)!, sLast = le(t, e + 4, 4)!, sOut = le(t, e + 8, 4)!
            guard let target = node(t, first: first, count: count, Int(le(t, e + 12, 4)!)), le(t, target, 1) == 0,
                  let g = group(t, target, its) else { continue }
            let lo = max(out, sIn), hi = min(out + last, sIn + sLast)
            guard lo <= hi, sOut + (lo - sIn) + (hi - lo) <= 0xffff_ffff, inBase + (lo - out) <= 0xffff_ffff else { continue }
            let mapping = IortMapping(segment: segment, inputBase: UInt32(inBase + (lo - out)), last: UInt32(hi - lo),
                                      outputBase: UInt32(sOut + (lo - sIn)), its: g.first, reaches: g.reaches, single: single)
            any = true
            guard emit(&s, each, mapping) else { return true }
        }
        return any
    }

    static func emit(_ s: inout IortSummary, _ each: (IortMapping) -> Bool, _ m: IortMapping) -> Bool {
        guard each(m) else { s.full = true; return false }
        s.mappings += 1
        return true
    }

    /// The node at `at`'s length, if its header and body lie inside the table.
    static func nodeLength(_ t: RawSpan, _ at: Int) -> Int? {
        guard at >= header, let size = le(t, at + 1, 2), size >= 16, at + Int(size) <= t.byteCount else { return nil }
        return Int(size)
    }

    /// A node's mapping count and the array's offset in the table, if the array lies inside the node.
    static func mappingArray(_ t: RawSpan, _ at: Int, _ size: Int) -> (Int, Int)? {
        let count = Int(le(t, at + 8, 4)!), offset = Int(le(t, at + 12, 4)!)
        guard count <= maxMappings else { return nil }
        if count == 0 { return (0, at) }
        guard offset >= 16, offset + count * mappingBytes <= size else { return nil }
        return (count, at + offset)
    }

    /// `offset` if it is one of the first `count` nodes of the list (a reference to anything else is not followed).
    static func node(_ t: RawSpan, first: Int, count: Int, _ offset: Int) -> Int? {
        var at = first, n = 0
        while n < count, at <= offset, let size = nodeLength(t, at) {
            if at == offset { return at }
            at += size; n += 1
        }
        return nil
    }

    /// An ITS group's first ITS id, and whether it lists `its`; nil for a group with none, or ids beyond the node.
    static func group(_ t: RawSpan, _ at: Int, _ its: UInt32) -> (first: UInt32, reaches: Bool)? {
        let size = nodeLength(t, at)!
        guard size >= 24, let n = le(t, at + 16, 4), n >= 1, n <= UInt64(maxIts), 20 + Int(n) * 4 <= size else { return nil }
        var reaches = false, i = 0
        while i < Int(n) { if le(t, at + 20 + i * 4, 4) == UInt64(its) { reaches = true }; i += 1 }
        return (UInt32(le(t, at + 20, 4)!), reaches)
    }

    /// `width` bytes at `offset`, little-endian; nil beyond the table.
    static func le(_ t: RawSpan, _ offset: Int, _ width: Int) -> UInt64? {
        guard offset >= 0, offset + width <= t.byteCount else { return nil }
        var v: UInt64 = 0, i = width - 1
        while i >= 0 { v = v << 8 | UInt64(t.load(fromByteOffset: offset + i, as: UInt8.self)); i -= 1 }
        return v
    }
}
