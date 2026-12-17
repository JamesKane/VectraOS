// [BM] The frame table on the development host (K.5): built from hand-made range tables, at two RAM sizes and with holes,
// checked against lib/memory's Sizing (S7) and for the properties the allocator promises: every frame in one state,
// nothing handed out twice, K.43 (zeroed), and refusals of what is not allocated.
import Testing
@testable import AthanorCore

struct RangeList: MemoryMap {
    var all: [Region]
    var count: Int { all.count }
    func region(_ i: Int) -> Region { all[i] }
}

extension Core {
@Suite struct FrameTableTests {
    static let ram: UInt64 = 0x4000_0000
    static let mib: UInt64 = 1 << 20
    static let gib: UInt64 = 1 << 30

    /// A handoff whose table is `ranges` (base, size, type), written where the loader writes it.
    static func handoff(_ ranges: [(UInt64, UInt64, UInt64)]) {
        Crucible.reset()
        func put(_ i: UInt64, _ v: UInt64) { Crucible.write(Handoff.base + i * 8, v) }
        let table = ram + 0x11000
        put(0, Handoff.magic); put(12, table); put(13, UInt64(ranges.count))
        for (n, r) in ranges.enumerated() {
            let at = table + UInt64(n) * 24
            Crucible.write(at, r.0); Crucible.write(at + 8, r.1); Crucible.write(at + 16, r.2)
        }
    }

    /// The kernel's two GiB, bootfs's range, and free RAM of `free` bytes after it (a hole of 1 MiB splits it in two).
    static func machine(freeMiB: UInt64) -> [(UInt64, UInt64, UInt64)] {
        let bootfs = ram + 2 * gib
        let first = bootfs + 16 * mib
        return [(ram, 2 * gib, Handoff.rangeKernel), (bootfs, 0x20_000, Handoff.rangeBootfs),
                (first, freeMiB * mib / 2, Handoff.rangeFree),
                (first + freeMiB * mib / 2 + mib, freeMiB * mib / 2, Handoff.rangeFree)]
    }

    @Test(arguments: [128 as UInt64, 1024]) func theTableMatchesSizingAndBalances(freeMiB: UInt64) throws {
        let ranges = Self.machine(freeMiB: freeMiB)
        Self.handoff(ranges)
        let booted = try #require(FrameTable.boot())
        // Sizing's frame table for the same map (the ranges that have records).
        let map = RangeList(all: ranges.filter { $0.2 == Handoff.rangeFree || $0.2 == Handoff.rangeBootfs }.map { Region(base: $0.0, length: $0.1) })
        let budget = Sizing.budget(map, Machine(cores: 4, translation: .aarch64_48))
        #expect(booted.recordBytes == budget.frameTable)
        #expect(booted.tableBytes == booted.recordBytes + 4096)
        #expect(FrameTable.balanced)
        #expect(FrameTable.total == (freeMiB * Self.mib + 0x20_000) / 4096)
        #expect(FrameTable.reservedFrames == 0x20_000 / 4096 + booted.tableBytes / 4096)   // bootfs and the table itself
        #expect(FrameTable.freeFrames == FrameTable.total - FrameTable.reservedFrames)
    }

    @Test func everyFrameIsHandedOutOnceAndTheseAreAllOfThem() throws {
        Self.handoff(Self.machine(freeMiB: 16))
        let booted = try #require(FrameTable.boot())
        var got: [UInt64] = []
        while let pa = FrameTable.alloc() { got.append(pa) }
        #expect(UInt64(got.count) == booted.free)
        #expect(FrameTable.freeFrames == 0 && FrameTable.allocatedFrames == booted.free && FrameTable.balanced)
        #expect(Set(got).count == got.count)                                     // none twice
        #expect(got == got.sorted())                                             // lowest first
        let tableEnd = booted.tableAddress + booted.tableBytes
        for pa in got {
            #expect(pa & 4095 == 0)
            #expect(pa < booted.tableAddress || pa >= tableEnd)                  // never the table's own frames
            #expect(FrameTable.state(of: pa) == .allocated)
        }
        let hole = Self.ram + 2 * Self.gib + 16 * Self.mib + 8 * Self.mib        // the 1 MiB hole between the two free ranges
        #expect(FrameTable.state(of: hole) == nil)
        #expect(!got.contains(hole))
        for pa in got.reversed() { #expect(FrameTable.free(pa)) }
        #expect(FrameTable.freeFrames == booted.free && FrameTable.allocatedFrames == 0 && FrameTable.balanced)
    }

    @Test func aFrameIsZeroedBeforeItIsSeen() throws {   // K.43
        Self.handoff(Self.machine(freeMiB: 8))
        _ = try #require(FrameTable.boot())
        let pa = try #require(FrameTable.alloc())
        Crucible.write(pa, 0xdead_beef); Crucible.write(pa + 4088, 0x1234)
        #expect(FrameTable.free(pa))
        let again = try #require(FrameTable.alloc())
        #expect(again == pa)                                                      // the last freed is the next out
        #expect(Crucible.readWord(pa) == 0 && Crucible.readWord(pa + 4088) == 0)
    }

    // The controls: each refusal the allocator promises, shown to refuse.
    @Test func whatIsNotAllocatedIsNotFreed() throws {
        Self.handoff(Self.machine(freeMiB: 8))
        let booted = try #require(FrameTable.boot())
        let pa = try #require(FrameTable.alloc())
        #expect(FrameTable.free(pa))
        #expect(!FrameTable.free(pa))                                             // twice
        #expect(!FrameTable.free(pa + 1))                                         // unaligned
        #expect(!FrameTable.free(booted.tableAddress))                            // the table's own frame is reserved
        #expect(!FrameTable.free(Self.ram + 2 * Self.gib))                        // bootfs's frame is reserved
        #expect(!FrameTable.free(Self.ram))                                       // the kernel's: no record
        #expect(FrameTable.balanced)
    }

    @Test func noRoomForTheTableIsNoTable() throws {
        let kernel = (Self.ram, 2 * Self.gib, Handoff.rangeKernel)
        Self.handoff([kernel, (Self.ram + 2 * Self.gib, 4096, Handoff.rangeFree)])
        #expect(FrameTable.boot() == nil)                                         // one frame cannot hold a header and its record
        Self.handoff([kernel, (Self.ram + 2 * Self.gib, 8192, Handoff.rangeFree)])
        let booted = try #require(FrameTable.boot())                              // two frames hold exactly the table: nothing left to give
        #expect(booted.free == 0 && FrameTable.alloc() == nil && FrameTable.balanced)
    }

    @Test func noHandoffIsNoTable() {
        Crucible.reset()
        #expect(FrameTable.boot() == nil)
    }
}
}

extension Core {
    @Suite struct DirectMapTests {
        @Test func aRangeTheMachineCannotMapGetsNoRecords() throws {
            let all = FrameTableTests.machine(freeMiB: 64)
            FrameTableTests.handoff(all)
            let withAll = try #require(FrameTable.boot())
            FrameTableTests.handoff(all)
            let second = all[3]                                                     // the second free range
            Crucible.unmappable = [(second.0, second.0 + second.1)]
            let withoutSecond = try #require(FrameTable.boot())
            #expect(withoutSecond.frames == withAll.frames - second.1 / 4096)
            #expect(FrameTable.state(of: second.0) == nil)                         // no record: not a frame the kernel has
            #expect(FrameTable.balanced)
        }

        @Test func everyRangeWithRecordsIsMappedFirst() throws {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 16))
            let booted = try #require(FrameTable.boot())
            #expect(Crucible.mapped.count >= 3)                                    // bootfs and both free ranges were asked for
            for (a, b) in Crucible.mapped { #expect(a & 4095 == 0 && b & 4095 == 0) }
            // The table's own frames are in the largest range, which was mapped before the header was written there.
            #expect(Crucible.mapped.contains { $0.0 <= booted.tableAddress && booted.tableAddress < $0.1 })
        }
    }
}
