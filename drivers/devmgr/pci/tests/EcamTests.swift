// [BM] The MCFG's allocations and the walk of their buses, on the host: a machine laid out as the Orange Pi 6 Plus's (four allocations of one
// base, none of them bus 0; a root port on each start bus, one device behind it) and QEMU virt's (one allocation from bus 0, everything on
// it). The walk must never read a bus no allocation decodes: on the board such a read stalls the core.
import Testing

@Suite struct EcamTests {
    /// An MCFG table: the header (44 bytes) and one 16-byte allocation for each range.
    static func mcfg(_ ranges: [(base: UInt64, segment: UInt64, start: UInt64, end: UInt64)]) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 44 + 16 * ranges.count)
        func put(_ at: Int, _ v: UInt64, _ n: Int) { var i = 0; while i < n { b[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))); i += 1 } }
        b[0] = 0x4d; b[1] = 0x43; b[2] = 0x46; b[3] = 0x47
        put(4, UInt64(b.count), 4)
        for (i, r) in ranges.enumerated() { let at = 44 + 16 * i; put(at, r.base, 8); put(at + 8, r.segment, 2); put(at + 10, r.start, 1); put(at + 11, r.end, 1) }
        return b
    }

    /// A configuration space: functions by (bus, slot, function), each a register file; every read is recorded.
    final class Machine {
        var functions: [(bus: UInt64, slot: UInt64, function: UInt64, regs: [Int: UInt32])] = []
        var reads: [(range: Int, bus: UInt64)] = []
        func add(_ bus: UInt64, _ slot: UInt64, _ fn: UInt64 = 0, id: UInt32, header: UInt32 = 0, secondary: UInt64? = nil, pcieType: UInt32? = nil, multi: Bool = false) {
            var regs: [Int: UInt32] = [0: id, 0xc: (header | (multi ? 0x80 : 0)) << 16]
            if let secondary { regs[0x18] = UInt32(secondary) << 8 | UInt32(bus) }
            if let pcieType { regs[4] = 0x10 << 16; regs[0x34] = 0x40; regs[0x40] = 0x10 | pcieType << 20 | 0x42 << 16 }
            functions.append((bus, slot, fn, regs))
        }
        func read(_ r: Int, _ bus: UInt64, _ slot: UInt64, _ fn: UInt64, _ offset: Int) -> UInt32 {
            reads.append((r, bus))
            for f in functions where f.bus == bus && f.slot == slot && f.function == fn { return f.regs[offset] ?? 0 }
            return 0xffff_ffff
        }
    }

    @Test func parsesEveryAllocation() {
        let r = EcamRange.parse(Self.mcfg([(0x2000_0000, 0, 192, 255), (0x2000_0000, 0, 144, 175), (0x2000_0000, 0, 96, 127), (0x2000_0000, 0, 48, 79)]))
        #expect(r.count == 4)
        #expect(r[1] == EcamRange(base: 0x2000_0000, segment: 0, start: 144, end: 175))
        #expect(r[0].busAddress(193) == 0x2000_0000 + (193 << 20))
        #expect(r[0].busAddress(0) == nil && r[0].busAddress(191) == nil)
        #expect(EcamRange.parse([0x4d, 0x43]).isEmpty)
    }

    @Test func boardWalksOnlyDecodedBuses() {
        let ranges = EcamRange.parse(Self.mcfg([(0x2000_0000, 0, 192, 255), (0x2000_0000, 0, 144, 175), (0x2000_0000, 0, 96, 127), (0x2000_0000, 0, 48, 79)]))
        let m = Machine()
        for (root, id) in [(UInt64(192), UInt32(0x5416_1344)), (144, 0xa80c_144d), (96, 0x8126_10ec), (48, 0x8126_10ec)] {
            m.add(root, 0, id: 0x0100_17cd, header: 1, secondary: root + 1, pcieType: 4)
            m.add(root + 1, 0, id: id)
        }
        let found = EcamWalk.walk(ranges, read: m.read)
        #expect(found.count == 8)
        #expect(found.map { $0.bus } == [192, 193, 144, 145, 96, 97, 48, 49])   // the table's order, which numbers the devices
        #expect(found[1].requester == 193 << 8 && found[0].header == 1 && found[1].header == 0)
        for read in m.reads { #expect(ranges[read.range].covers(read.bus)) }
        #expect(!m.reads.contains { $0.bus == 0 })
        // below a root port only device 0 is read
        #expect(m.reads.filter { $0.bus == 193 }.count <= 4)
    }

    @Test func bridgeOutsideItsRangeIsNotFollowed() {
        let ranges = [EcamRange(base: 0x1000_0000, segment: 1, start: 16, end: 17)]
        let m = Machine()
        m.add(16, 0, id: 0x1_1234, header: 1, secondary: 40)                      // a secondary bus the allocation does not decode
        m.add(16, 1, id: 0x2_1234, header: 1, secondary: 16)                      // a loop back to its own bus
        m.add(16, 2, id: 0x3_1234, header: 1, secondary: 17)                      // a PCI bridge (no PCI Express port): every device behind it
        m.add(17, 5, id: 0x4_1234)
        let found = EcamWalk.walk(ranges, read: m.read)
        #expect(found.map { $0.slot } == [0, 1, 2, 5])
        #expect(found.allSatisfy { $0.segment == 1 })
        for read in m.reads { #expect(read.bus == 16 || read.bus == 17) }
    }

    @Test func qemuVirtIsBusZero() {
        let ranges = EcamRange.parse(Self.mcfg([(0x40_1000_0000, 0, 0, 255)]))
        let m = Machine()
        m.add(0, 0, id: 0x0008_1b36)
        m.add(0, 2, id: 0x11e8_1234)
        m.add(0, 3, 0, id: 0x1001_1af4, multi: true)
        m.add(0, 3, 1, id: 0x1052_1af4)
        let found = EcamWalk.walk(ranges, read: m.read)
        #expect(found.map { $0.requester } == [0, 2 << 3, 3 << 3, 3 << 3 | 1])
        #expect(m.reads.allSatisfy { $0.bus == 0 })
    }
}
