// The IORT walk on synthetic tables: root complexes to ITS groups, directly and through an SMMUv3, single mappings, and tables the
// walk must not trust (cut short, a reference to no node, mapping arrays outside their node, a count past the bound).
import AcpiRoot
import Testing

/// An IORT built by hand: nodes appended after the 48-byte header, each returning its offset, so a later node can refer to an earlier one.
struct IortBuilder {
    var b = [UInt8](repeating: 0, count: 48)
    var nodes = 0

    mutating func put(_ at: Int, _ v: UInt64, _ width: Int) {
        if b.count < at + width { b += [UInt8](repeating: 0, count: at + width - b.count) }
        for i in 0..<width { b[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))) }
    }

    /// (input base, number of ids less one, output base, output reference, flags)
    typealias Map = (UInt32, UInt32, UInt32, Int, UInt32)

    mutating func node(type: UInt8, body: Int, maps: [Map], extra: (inout IortBuilder, Int) -> Void = { _, _ in }) -> Int {
        let at = b.count, length = body + maps.count * 20
        put(at, UInt64(type), 1); put(at + 1, UInt64(length), 2)
        put(at + 8, UInt64(maps.count), 4); put(at + 12, maps.isEmpty ? 0 : UInt64(body), 4)
        put(at + length - 1, 0, 1)
        for (i, m) in maps.enumerated() {
            let e = at + body + i * 20
            put(e, UInt64(m.0), 4); put(e + 4, UInt64(m.1), 4); put(e + 8, UInt64(m.2), 4); put(e + 12, UInt64(m.3), 4); put(e + 16, UInt64(m.4), 4)
        }
        extra(&self, at)
        nodes += 1
        return at
    }

    mutating func its(_ ids: [UInt32]) -> Int {
        node(type: 0, body: 20 + 4 * ids.count, maps: []) { t, at in
            t.put(at + 16, UInt64(ids.count), 4)
            for (i, id) in ids.enumerated() { t.put(at + 20 + 4 * i, UInt64(id), 4) }
        }
    }

    mutating func rootComplex(segment: UInt32, _ maps: [Map]) -> Int {
        node(type: 2, body: 36, maps: maps) { t, at in t.put(at + 28, UInt64(segment), 4) }
    }

    /// An SMMUv3 whose own interrupts are messages: its mapping `own` is its own DeviceID, not requester ids.
    mutating func smmuv3(own: UInt32, _ maps: [Map]) -> Int {
        node(type: 4, body: 68, maps: maps) { t, at in t.put(at + 16, 0x2b40_0000, 8); t.put(at + 64, UInt64(own), 4) }
    }

    func table() -> [UInt8] {
        var t = self
        t.put(0, 0x5452_4f49, 4); t.put(4, UInt64(t.b.count), 4); t.put(8, 5, 1)
        t.put(36, UInt64(nodes), 4); t.put(40, 48, 4)
        return t.b
    }
}

func walk(_ bytes: [UInt8], its: UInt32) -> (IortSummary, [IortMapping]) {
    var found: [IortMapping] = []
    let s = bytes.withUnsafeBytes { raw in
        Iort.rootComplexMappings(unsafe RawSpan(_unsafeBytes: raw), its: its) { found.append($0); return true }
    }
    return (s, found)
}

@Suite struct IortTests {
    @Test func aRootComplexReachesAnItsWithAnOffset() {
        var t = IortBuilder()
        let g = t.its([3, 4])
        _ = t.rootComplex(segment: 0, [(0, 0xff, 0x1000, g, 0), (0x200, 0xf, 0x2000, g, 0)])
        let (s, m) = walk(t.table(), its: 4)
        #expect(s.valid && s.rootComplexes == 1 && s.mappings == 2 && s.dropped == 0 && !s.full)
        #expect(m == [IortMapping(segment: 0, inputBase: 0, last: 0xff, outputBase: 0x1000, its: 3, reaches: true, single: false),
                      IortMapping(segment: 0, inputBase: 0x200, last: 0xf, outputBase: 0x2000, its: 3, reaches: true, single: false)])
        #expect(walk(t.table(), its: 9).1.allSatisfy { !$0.reaches })                       // a group that does not list the ITS asked about
    }

    @Test func throughAnSmmuv3TheRangesCompose() {
        var t = IortBuilder()
        let g = t.its([0])
        // The SMMU's mapping 0 is its own interrupts (single, skipped); mapping 1 carries stream ids 0x100 to 0x1ff to DeviceIDs 0x8100 on.
        let smmu = t.smmuv3(own: 0, [(0, 0, 0x9999, g, 1), (0x100, 0xff, 0x8100, g, 0)])
        _ = t.rootComplex(segment: 1, [(0, 0x1ff, 0x80, smmu, 0)])                          // requester ids 0 to 0x1ff become stream ids 0x80 to 0x27f
        let (s, m) = walk(t.table(), its: 0)
        #expect(s.valid && s.rootComplexes == 1 && s.mappings == 1 && s.dropped == 0)
        // Only stream ids 0x100 to 0x1ff go on: requester ids 0x80 to 0x17f.
        #expect(m == [IortMapping(segment: 1, inputBase: 0x80, last: 0xff, outputBase: 0x8100, its: 0, reaches: true, single: false)])
    }

    @Test func aSingleMappingIsOneId() {
        var t = IortBuilder()
        let g = t.its([5])
        let smmu = t.smmuv3(own: 7, [(0x40, 0x3f, 0x700, g, 0)])                            // own index past the mappings: none of them is its own
        _ = t.rootComplex(segment: 0, [(0x1234, 0xffff, 0x42, g, 1)])
        _ = t.rootComplex(segment: 2, [(0, 0, 0x50, smmu, 1)])                             // single through the SMMU: stream id 0x50 -> 0x710
        let (s, m) = walk(t.table(), its: 5)
        #expect(s.rootComplexes == 2 && s.mappings == 2 && s.dropped == 0)
        #expect(m == [IortMapping(segment: 0, inputBase: 0x1234, last: 0, outputBase: 0x42, its: 5, reaches: true, single: true),
                      IortMapping(segment: 2, inputBase: 0, last: 0, outputBase: 0x710, its: 5, reaches: true, single: true)])
    }

    @Test func idsNoMappingCoversAreDropped() {
        var t = IortBuilder()
        let g = t.its([0])
        let smmu = t.smmuv3(own: 9, [(0x100, 0xff, 0x8100, g, 0)])
        let named = t.node(type: 1, body: 40, maps: [])                                      // a named component: not a place a root complex maps to
        _ = t.rootComplex(segment: 0, [(0, 0x7f, 0, smmu, 0),                               // stream ids 0 to 0x7f: below the SMMU's range
                                       (0, 0xf, 0, named, 0),
                                       (0, 0xf, 0, 49, 0)])                                  // a reference inside the first node, not to one
        let (s, m) = walk(t.table(), its: 0)
        #expect(s.valid && s.rootComplexes == 1 && s.mappings == 0 && s.dropped == 3)
        #expect(m.isEmpty)
    }

    @Test func aCorruptOrTruncatedTableIsNotTrusted() {
        var t = IortBuilder()
        let g = t.its([0])
        _ = t.rootComplex(segment: 0, [(0, 0xffff, 0, g, 0)])
        let whole = t.table()
        #expect(walk(whole, its: 0).0.mappings == 1)
        // Cut inside the root complex: its node runs past the table, so the walk stops before it.
        let cut = Array(whole[0..<(whole.count - 10)])
        let (s1, m1) = walk(cut, its: 0)
        #expect(s1.valid && s1.rootComplexes == 0 && m1.isEmpty)
        // A header shorter than the IORT's, and a signature that is not IORT.
        #expect(!walk(Array(whole[0..<40]), its: 0).0.valid)
        var wrong = whole; wrong[0] = UInt8(ascii: "X")
        #expect(!walk(wrong, its: 0).0.valid)
        // The node array's offset beyond the table; a node count far past the bound.
        var far = whole; far[40] = 0xff; far[41] = 0xff
        #expect(!walk(far, its: 0).0.valid)
        var many = whole; many[36] = 0xff; many[37] = 0xff; many[38] = 0xff; many[39] = 0xff
        #expect(walk(many, its: 0).0.mappings == 1)
        // A mapping array past its node: the root complex counts, its mappings are dropped.
        var spill = whole
        let rc = 48 + 24
        spill[rc + 8] = 2                                                                  // two mappings in a node that holds one
        let (s2, m2) = walk(spill, its: 0)
        #expect(s2.rootComplexes == 1 && s2.dropped == 1 && m2.isEmpty)
        // An ITS group that claims more ids than its node holds reaches nothing.
        var group = whole
        group[48 + 16] = 40
        #expect(walk(group, its: 0).0.dropped == 1)
    }

    @Test func aFullSinkStopsTheWalk() {
        var t = IortBuilder()
        let g = t.its([0])
        _ = t.rootComplex(segment: 0, [(0, 0, 0, g, 0), (1, 0, 1, g, 0), (2, 0, 2, g, 0)])
        var n = 0
        let s = t.table().withUnsafeBytes { raw in
            Iort.rootComplexMappings(unsafe RawSpan(_unsafeBytes: raw), its: 0) { _ in n += 1; return n <= 2 }
        }
        #expect(s.full && s.mappings == 2)
    }
}
