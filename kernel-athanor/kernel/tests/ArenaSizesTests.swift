// [BM] How many objects of each kind a machine can hold (core/ArenaSizes.swift), that what goes with an arena is as large as the largest, and what is
// said when one, or a handle table, is full.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct ArenaSizesTests {
        static let gib: UInt64 = 1 << 18                                       // in frames
        static let kinds: [Kind] = [.domain, .memory, .thread, .schedContext, .endpoint, .signal, .waitSet, .doorbell, .lease, .window, .line, .stream, .trap]
        /// What an arena of so many frames holds, without its memory: the formula's own check is `anArenaUsesItsWholeRun`.
        static func slots(_ frames: UInt64) -> UInt64 { var n = frames * 64 - 1; while Arena.bytes(slots: n) > frames * 4096 { n -= 1 }; return n }
        static func most(_ k: Kind) -> UInt64 { slots(ArenaSizes.frames(k, ram: ~0 >> 16)) }

        @Test func theSizesByRam() {
            func table(_ ram: UInt64) -> [UInt64] { [Kind.memory, .signal, .doorbell, .endpoint, .waitSet, .thread, .schedContext, .domain, .lease, .window, .line, .stream, .trap].map { ArenaSizes.frames($0, ram: ram) } }
            #expect(table(4096) == Array(repeating: 8, count: 13))                                         // 16 MiB: the floor
            #expect(table(Self.gib) == [64, 64, 64, 64, 64, 32, 32, 16, 8, 8, 8, 8, 8])
            #expect(table(4 * Self.gib) == [256, 256, 256, 256, 256, 32, 32, 16, 8, 8, 8, 8, 8])
            #expect(table(32 * Self.gib) == [1024, 1024, 1024, 1024, 256, 32, 32, 16, 8, 8, 8, 8, 8])
            let kib = [1, 4, 32].map { table($0 * Self.gib).reduce(0, +) * 4 }
            #expect(kib == [1760, 5600, 17888])                                                           // what they cost
            #expect([8, 16, 32, 64, 256, 1024].map(Self.slots) == [510, 1021, 2043, 4087, 16351, 65407])
        }

        /// Everything kept for each object of a kind elsewhere has room for the largest arena of it.
        @Test func whatGoesWithAnArenaIsAsLarge() {
            #expect(Self.most(.lease) <= LeaseNotices.slots && Self.most(.lease) <= Lines.maxLeases)
            #expect(Self.most(.window) <= WindowTable.slots)
            #expect(Self.most(.signal) <= 0xffff)                              // a lease's notice names index + 1 in 16 bits
            #expect(Self.most(.window) <= 0xffff && Self.most(.lease) <= 0xffff)
            #expect(Self.most(.domain) + 512 < AddressSpaceIds.capacity)
            #expect(Self.most(.thread) <= 0xfff)                               // the sampler's thread number
            #expect(Self.kinds.allSatisfy { Self.most($0) < 1 << 24 })         // an index in a note of a full arena, a thread id's
        }

        static let at: UInt64 = 0x4100_0000
        static func arena(frames: UInt64) -> UInt64 { Crucible.reset(); return Arena.format(at: at, bytes: frames * 4096, kind: .supply)! }

        @Test(arguments: [1, 8, 9, 64, 256, 1024] as [UInt64]) func anArenaUsesItsWholeRun(frames: UInt64) {
            let n = Self.arena(frames: frames)
            #expect(n == Self.slots(frames) && Arena.frames(Self.at) == frames && Arena.room(Self.at) == n && Arena.next(Self.at, 0) == nil)
        }

        /// The largest arena: every slot is given once, then none; a walk finds them all, in order; one given back is the one given next.
        @Test func theLargestArenaFillsAndEmpties() {
            let n = Self.arena(frames: 1024)
            var generations: [UInt64] = [], wrong = 0
            for k in 0..<n { guard let m = Arena.allocate(Self.at, data: k), m.index == k else { wrong += 1; break }; generations.append(m.generation) }
            #expect(wrong == 0 && Arena.allocate(Self.at, data: 0) == nil && Arena.room(Self.at) == 0)
            var seen: UInt64 = 0, i = Arena.next(Self.at, 0)
            while let k = i { if k != seen { wrong += 1 }; seen += 1; i = Arena.next(Self.at, k + 1) }
            #expect(seen == n && wrong == 0)
            for k in [n - 1, 64, 0, 40_000] {
                #expect(Arena.destroy(Self.at, k, generation: generations[Int(k)]) && Arena.room(Self.at) == 1)
                let m = Arena.allocate(Self.at, data: 1)
                #expect(m?.index == k && m!.generation > generations[Int(k)] && Arena.allocate(Self.at, data: 0) == nil)
                generations[Int(k)] = m!.generation
            }
            for k in 0..<n { if !Arena.destroy(Self.at, k, generation: generations[Int(k)]) { wrong += 1 } }
            #expect(wrong == 0 && Arena.room(Self.at) == n && Arena.next(Self.at, 0) == nil)
        }

        /// A walk goes from object to object, and an object destroyed but still pinned is there until its last pin.
        @Test func aWalkFindsWhatIsNotOver() {
            let n = Self.arena(frames: 8)
            var g: [UInt64] = []
            for k in 0..<n { g.append(Arena.allocate(Self.at, data: k)!.generation) }
            for k in 0..<n where ![0, 63, 64, 300, n - 1].contains(k) { Arena.destroy(Self.at, k, generation: g[Int(k)]) }
            #expect(Arena.pinPresent(Self.at, 300)); Arena.destroy(Self.at, 300, generation: g[300])
            func walk() -> [UInt64] { var out: [UInt64] = [], i = Arena.next(Self.at, 0); while let k = i { out.append(k); i = Arena.next(Self.at, k + 1) }; return out }
            #expect(walk() == [0, 63, 64, 300, n - 1])
            Arena.unpin(Self.at, 300)
            #expect(walk() == [0, 63, 64, n - 1] && Arena.next(Self.at, n) == nil)
        }

        /// RAM in eleven pieces, none with a run of the size wanted: the longest half there is.
        @Test func aSplitMachineGetsSmallerArenas() throws {
            let mib: UInt64 = 1 << 20, ram = FrameTableTests.ram + 2 * FrameTableTests.gib
            var ranges: [(UInt64, UInt64, UInt64)] = [(FrameTableTests.ram, 2 * FrameTableTests.gib, Handoff.rangeKernel)]
            for k in 0..<11 as Range<UInt64> { ranges.append((ram + k * 2 * mib, k == 5 ? mib : mib / 8, Handoff.rangeFree)) }     // 128 KiB each, and one of 1 MiB with the table in it
            FrameTableTests.handoff(ranges); _ = try #require(FrameTable.boot(pool: 0))
            let free = FrameTable.freeFrames
            let whole = ArenaSizes.make(.memory, ram: 32 * Self.gib), next = ArenaSizes.make(.signal, ram: 32 * Self.gib)
            #expect(Arena.frames(whole) == 128 && Arena.frames(next) == 64)
            #expect(FrameTable.freeFrames == free - Arena.frames(whole) - Arena.frames(next) && FrameTable.balanced)
            while ArenaSizes.make(.lease, ram: 0) != 0 {}
            #expect(ArenaSizes.make(.memory, ram: 32 * Self.gib) == 0)
        }

        nonisolated(unsafe) static var told: [[UInt64]] = []
        static func s(_ w: IpcTests.World, _ n: Call, _ a: UInt64...) -> UInt64 { HandleCountTests.s(w, n, a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 0, a.count > 2 ? a[2] : 0) }

        /// A full arena is told of once, with its kind and who asked, not at each refusal, nor when one object goes and another comes; and again once an
        /// eighth of it has been free. Another kind is told of by itself.
        @Test func aFullArenaIsToldOfOnce() throws {
            let w = IpcTests.world()
            CapTable.setCounting(Domain.capTable(w.dom), true)
            unsafe Self.told = []; unsafe Full.begins = { unsafe ArenaSizesTests.told.append([UInt64($0), $1, $2]) }
            defer { unsafe Full.begins = nil }
            let me = Domain.selfIndex(w.dom), noMemory = UInt64(Status.noMemory.rawValue)
            func fill(_ n: Call) -> [UInt64] { var made: [UInt64] = []; while Self.s(w, n) == 0 { made.append(HandleCountTests.r1(w)) }; return made }
            var signals = fill(.signalCreate)
            let once: [[UInt64]] = [[UInt64(Kind.signal.rawValue), me, 0]]
            #expect(signals.count > 400 && Arena.room(Kernel.arena(.signal)) == 0 && (unsafe Self.told) == once)
            #expect(Self.s(w, .signalCreate) == noMemory && (unsafe Self.told) == once)
            #expect(Self.s(w, .capClose, signals.removeLast()) == 0 && Self.s(w, .signalCreate) == 0)
            signals.append(HandleCountTests.r1(w))
            #expect(Self.s(w, .signalCreate) == noMemory && (unsafe Self.told) == once)
            for h in signals.suffix(100) { #expect(Self.s(w, .capClose, h) == 0) }
            signals.removeLast(100)
            signals += fill(.signalCreate)
            #expect(unsafe Self.told == once + once)
        }

        /// So is a full handle table: by its domain, whoever asked.
        @Test func aFullHandleTableIsToldOfOnce() throws {
            let w = IpcTests.world(), table = Domain.capTable(w.dom), me = Domain.selfIndex(w.dom)
            CapTable.setCounting(table, true)
            unsafe Self.told = []; unsafe Full.begins = { unsafe ArenaSizesTests.told.append([UInt64($0), $1, $2]) }
            defer { unsafe Full.begins = nil }
            #expect(Self.s(w, .signalCreate) == 0); let one = HandleCountTests.r1(w)
            #expect(Self.s(w, .capInfo, one) == 0); let rights = Crucible.readWord(w.fs + 16)
            func fill() -> [UInt64] { var made: [UInt64] = []; while Self.s(w, .capCopy, one, rights) == 0 { made.append(HandleCountTests.r1(w)) }; return made }
            let made = fill(), once = [[0, me, CapTable.owner(table)]]
            #expect(CapTable.used(table) == CapTable.limit && (unsafe Self.told) == once)
            #expect(Self.s(w, .capCopy, one, rights) != 0 && (unsafe Self.told) == once)
            for h in made.suffix(Int(CapTable.limit / 8 + 1)) { #expect(Self.s(w, .capClose, h) == 0) }
            _ = fill()
            #expect(unsafe Self.told == once + once)
        }
    }
}
