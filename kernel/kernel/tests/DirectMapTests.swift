// [BM] The direct map's walk (core/DirectMap.swift) on both architectures' table formats: tables are built in the host's memory and read
// back entry by entry, so what is checked is what the machine's walker would find.
import Testing
@testable import AthanorCore

extension Core {
@Suite struct DirectMapWalkTests {
    static let root: UInt64 = 0x10_0000, pool: UInt64 = 0x20_0000
    static let gib: UInt64 = 1 << 30, mib: UInt64 = 1 << 20
    static let formats = [MapFormat.aarch64, MapFormat.x86]

    enum Seen: Equatable { case nothing, ram(writable: Bool), device }

    static func tables(_ f: MapFormat, pages: UInt64 = 64) -> DirectMap.Tables {
        Crucible.reset()
        return DirectMap.Tables(root: root, pool: pool, poolPages: pages, format: f)
    }
    static func block(_ pa: UInt64, _ type: UInt64, _ f: MapFormat) -> UInt64 { pa | f.attributes | f.blockBits | type | f.readWrite }

    /// The page at `pa` as a walk finds it. A leaf that maps another address is a failure.
    static func walk(_ t: DirectMap.Tables, _ pa: UInt64) -> Seen {
        let f = t.format
        var table = t.root, shift: UInt64 = 30
        while true {
            let e = Crucible.readWord(table + (pa >> shift & 511) * 8)
            if e & 1 == 0 { return .nothing }
            if shift == 12 || e & f.leafMask == f.leafValue {
                #expect(e & f.addressMask == pa & ~((1 << shift) - 1))
                #expect(e & f.attributes == f.attributes)
                if shift == 12 { #expect(e & f.pageBits == f.pageBits) }
                if e & f.typeMask == f.device { return .device }
                #expect(e & f.typeMask == f.normal)
                return .ram(writable: e & f.accessMask == f.readWrite)
            }
            table = e & f.addressMask; shift -= 9
        }
    }

    @Test(arguments: [0, 1]) func aRangeIsMappedToThePageAndNoFurther(_ n: Int) {
        var t = Self.tables(Self.formats[n])
        let from = Self.gib - 3 * 4096, to = 3 * Self.gib + 5 * Self.mib + 4096        // three pages, two whole GiB, two of 2 MiB, 1 MiB and a page
        #expect(DirectMap.map(&t, from, to - from, .ram(writable: true)))
        for pa in [from, Self.gib - 4096, Self.gib, 2 * Self.gib + 77 * 4096, 3 * Self.gib, to - Self.mib, to - 4096] {
            #expect(Self.walk(t, pa) == .ram(writable: true))
        }
        #expect(Self.walk(t, from - 4096) == .nothing && Self.walk(t, to) == .nothing)
        #expect(t.used == 4 && t.broken == 0)                                            // two tables at each end: the whole GiBs are leaves
        #expect(DirectMap.map(&t, from, to - from, .ram(writable: true)))                // again: nothing changes
        #expect(t.used == 4 && t.broken == 0)
    }

    /// RAM in a GiB the boot table maps as a device: it becomes RAM, the rest of the GiB stays the device's, and no page is both.
    @Test(arguments: [0, 1]) func ramThatSharesADevicesBlock(_ n: Int) {
        let f = Self.formats[n]
        var t = Self.tables(f)
        Crucible.write(Self.root + 8, Self.block(Self.gib, f.device, f))
        let drops = Crucible.translationDrops
        let from = Self.gib + 6 * Self.mib + 4096, size = 5 * Self.mib
        #expect(DirectMap.map(&t, from, size, .ram(writable: true)))
        for pa in stride(from: Self.gib, to: Self.gib + 16 * Self.mib, by: 4096) {
            #expect(Self.walk(t, pa) == (pa >= from && pa < from + size ? .ram(writable: true) : .device))
        }
        #expect(Self.walk(t, 2 * Self.gib - 4096) == .device)
        #expect(t.broken > 0 && UInt64(Crucible.translationDrops - drops) == t.broken + 1)   // every changed leaf was broken first, and once at the end
    }

    @Test(arguments: [0, 1]) func aDeviceIsNeverMappedOverRam(_ n: Int) {
        let f = Self.formats[n]
        var t = Self.tables(f)
        #expect(DirectMap.map(&t, Self.gib, Self.gib, .ram(writable: true)))
        #expect(!DirectMap.map(&t, Self.gib + 4096, 4096, .device))
        #expect(Self.walk(t, Self.gib + 4096) == .ram(writable: true) && t.broken == 0)
        #expect(DirectMap.map(&t, 2 * Self.gib + 0x4000, 0x4000, .device))
        #expect(Self.walk(t, 2 * Self.gib + 0x4000) == .device && Self.walk(t, 2 * Self.gib) == .nothing)
    }

    /// Read-only and writable RAM side by side in one 2 MiB, whichever comes first; asking for less than there is changes nothing.
    @Test(arguments: [0, 1]) func readOnlyBesideWritable(_ n: Int) {
        var t = Self.tables(Self.formats[n])
        let end = Self.gib + 33 * Self.mib + 3 * 4096
        #expect(DirectMap.map(&t, Self.gib, end - Self.gib, .ram(writable: false)))
        #expect(DirectMap.map(&t, end, Self.gib, .ram(writable: true)))
        #expect(Self.walk(t, end - 4096) == .ram(writable: false) && Self.walk(t, end) == .ram(writable: true))
        #expect(DirectMap.map(&t, end, 4096, .ram(writable: false)))
        #expect(Self.walk(t, end) == .ram(writable: true))
        #expect(DirectMap.map(&t, Self.gib + 4096, 4096, .ram(writable: true)))          // and writable inside a read-only leaf
        #expect(Self.walk(t, Self.gib + 4096) == .ram(writable: true) && Self.walk(t, Self.gib) == .ram(writable: false))
    }

    @Test(arguments: [0, 1]) func whatCannotBeMappedIsSaid(_ n: Int) {
        let f = Self.formats[n]
        var t = Self.tables(f, pages: 1)
        #expect(!DirectMap.map(&t, 4096, 4096, .ram(writable: true)))                    // two tables are needed
        #expect(!DirectMap.map(&t, 4096, 4096, .ram(writable: true)))                    // and still are
        t = Self.tables(f, pages: 1)
        Crucible.write(Self.root, Self.block(0, f.device, f))
        #expect(!DirectMap.map(&t, 4096, 4096, .ram(writable: true)))
        #expect(!DirectMap.map(&t, 512 * Self.gib - 4096, 8192, .ram(writable: true)))
        #expect(!DirectMap.map(&t, 4096, 100, .ram(writable: true)))
        t = Self.tables(f)
        Crucible.write(Self.root, Self.block(Self.gib, f.normal, f))                     // an entry that maps another address stays
        #expect(!DirectMap.map(&t, 0, Self.gib, .ram(writable: true)))
        #expect(Crucible.readWord(Self.root) == Self.block(Self.gib, f.normal, f))
    }

    /// A failed split leaves the leaf as it was.
    @Test(arguments: [0, 1]) func noPageForASplit(_ n: Int) {
        let f = Self.formats[n]
        var t = Self.tables(f, pages: 0)
        Crucible.write(Self.root, Self.block(0, f.device, f))
        #expect(!DirectMap.map(&t, 0, 4096, .ram(writable: true)))
        #expect(Self.walk(t, 4096) == .device)
    }
}

@Suite struct LeftOutTests {
    /// Firmware's leavings: ranges of odd sizes below the kernel's and above it. Every one is in the table, to the page.
    @Test func theTableHoldsEveryFreeRange() throws {
        let mib = FrameTableTests.mib, ram = FrameTableTests.ram, gib = FrameTableTests.gib
        let free: [(UInt64, UInt64)] = [(0x8_0000, 0x1_0000), (0x20_0000 + 4096, 3 * mib), (0x1000_0000, 4096),
                                        (ram + 2 * gib + 0x21_000, 64 * mib + 5 * 4096), (ram + 3 * gib - 3 * 4096, 2 * gib + 7 * 4096)]
        var ranges = free.map { ($0.0, $0.1, Handoff.rangeFree) }
        ranges.insert((ram, 2 * gib, Handoff.rangeKernel), at: 3); ranges.insert((ram + 2 * gib, 0x20_000, Handoff.rangeBootfs), at: 4)
        FrameTableTests.handoff(ranges)
        FrameTable.mapRanges()
        let booted = try #require(FrameTable.boot(pool: 256))
        #expect(booted.frames == free.reduce(0x20) { $0 + $1.1 / 4096 })
        for i in 0..<Handoff.rangeCount { #expect(FrameTable.leftOut(i) == 0) }
        for r in free { #expect(FrameTable.state(of: r.0) != nil && FrameTable.state(of: r.0 + r.1 - 4096) != nil) }
        #expect(ContiguousPool.base == 0x30_0000)            // the lowest place that fits
        #expect(FrameTable.balanced)
    }

    @Test func aRangeTheMachineCannotMapIsCounted() throws {
        let all = FrameTableTests.machine(freeMiB: 64)
        FrameTableTests.handoff(all)
        Crucible.unmappable = [(all[3].0, all[3].0 + 4096)]
        _ = try #require(FrameTable.boot())
        #expect((0..<Handoff.rangeCount).map { FrameTable.leftOut($0) } == [0, 0, 0, all[3].1 / 4096])
    }
}
}
