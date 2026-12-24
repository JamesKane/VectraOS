// [BM] The contiguous pool (core/ContiguousPool.swift) and the memory made of it: runs are aligned, consecutive and zeroed, never overlap, and join up
// again however they come back; what a run costs does not grow with RAM; the counts hold; a run lives as long as anything holds it.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct ContiguousPoolTests {
        static func boot(freeMiB: UInt64 = 32, pool: UInt64? = 256) {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: freeMiB)); _ = FrameTable.boot(pool: pool)
        }
        static func giveBack(_ run: UInt64, _ n: UInt64) { for i in 0..<n { #expect(FrameTable.free(run + i * 4096)) } }

        @Test func thePoolIsAShareOfTheRamUpToItsLimit() {
            #expect(ContiguousPool.frames(forFree: 63 << 8) == 0)                                   // under 64 MiB: none
            #expect(ContiguousPool.frames(forFree: 64 << 8) == 512)
            #expect(ContiguousPool.frames(forFree: 259_412) == 4096)                                // a little under 1 GiB: 16 MiB
            #expect(ContiguousPool.frames(forFree: 1 << 30) == 32768)
            #expect(ContiguousPool.frames(forFree: 1 << 20) == 32768 && ContiguousPool.frames(forFree: 1 << 20 - 1) == 16384)      // 4 GiB, and less
            Self.boot(freeMiB: 128, pool: nil)
            #expect(ContiguousPool.frames == 1024 && ContiguousPool.freeFrames == 1024 && FrameTable.balanced)
            #expect(ContiguousPool.base & (1024 * 4096 - 1) == 0)
        }

        /// Ordinary allocation never takes the pool's frames, and the pool is not under the table.
        @Test func thePoolIsKeptFromTheOtherAllocators() throws {
            Self.boot()
            let base = ContiguousPool.base, end = base + 256 * 4096, free = FrameTable.freeFrames
            #expect(FrameTable.state(of: base) == .free && FrameTable.state(of: end - 4096) == .free)
            #expect(FrameTable.allocRun(1024, above: base) != nil)
            var taken: UInt64 = 1024
            while let f = FrameTable.alloc() { if f >= base, f < end { Issue.record("a pool frame"); break }; taken += 1 }
            #expect(taken == free - 256 && FrameTable.freeFrames == 256 && FrameTable.balanced)
            #expect(ContiguousPool.alloc(256, alignLog2: 0) == base && FrameTable.freeFrames == 0 && FrameTable.balanced)
        }

        /// A run for a device that reaches only part of RAM: from inside it, out of the middle of the free list, which stays whole.
        @Test func aRunIsTakenFromTheRamADeviceReaches() throws {
            Self.boot()
            let some = try #require(FrameTable.allocRun(64, align: 8)), free = FrameTable.freeFrames
            for i in 0..<64 as Range<UInt64> where i % 8 != 0 { #expect(FrameTable.free(some + i * 4096)) }    // seven free of every eight
            #expect(FrameTable.take(8, from: some, to: some + 64 * 4096, align: 4096) == nil)
            #expect(FrameTable.take(7, from: some, to: some + 64 * 4096, align: 0x8000) == nil)                  // the aligned ones are not free
            #expect(FrameTable.take(7, from: some, to: some + 64 * 4096, align: 4096) == some + 4096)
            #expect(FrameTable.take(4, from: some + 4 * 4096, to: some + 64 * 4096, align: 4 * 4096) == some + 12 * 4096)
            #expect(FrameTable.freeFrames == free + 56 - 11 && FrameTable.balanced)
            let pool = ContiguousPool.base
            #expect(FrameTable.take(1, from: pool, to: pool + 256 * 4096, align: 4096) == nil)                  // the pool's are its own
            var seen = Set<UInt64>()
            while let f = FrameTable.alloc() { #expect(seen.insert(f).inserted) }
            #expect(seen.count == Int(free + 56 - 11 - 256) && !seen.contains(some + 4096) && FrameTable.balanced)
            for f in seen { #expect(FrameTable.free(f)) }
            #expect(FrameTable.freeFrames == free + 56 - 11)
        }

        /// A free range that cannot hold the pool aligned gives a smaller one.
        @Test func aPoolThatDoesNotFitIsHalved() {
            Self.boot(freeMiB: 8, pool: 2048)                                                       // two ranges of 4 MiB, one with the table in it
            #expect(ContiguousPool.frames > 0 && ContiguousPool.frames < 2048 && ContiguousPool.base & (ContiguousPool.frames * 4096 - 1) == 0)
            #expect(FrameTable.balanced)
        }

        @Test func aRunIsAlignedZeroedAndItsOddTailIsNotLost() throws {
            Self.boot()
            let dirty = try #require(ContiguousPool.alloc(256, alignLog2: 0))
            for i in 0..<256 as Range<UInt64> { Crucible.writeWord(dirty + i * 4096 + 8, ~0) }
            Self.giveBack(dirty, 256)
            let a = try #require(ContiguousPool.alloc(5, alignLog2: 0)), b = try #require(ContiguousPool.alloc(1, alignLog2: 16))
            #expect(b & 0xffff == 0)
            for i in 0..<5 as Range<UInt64> { #expect(Crucible.readWord(a + i * 4096 + 8) == 0 && FrameTable.state(of: a + i * 4096) == .allocated) }
            #expect(ContiguousPool.freeFrames == 250 && FrameTable.balanced)
            var singles: [UInt64] = []
            while let f = ContiguousPool.alloc(1, alignLog2: 12) { singles.append(f) }                 // every frame past the two runs is still there
            #expect(singles.count == 250 && Set(singles + (0..<5).map { a + $0 * 4096 } + [b]).count == 256)
        }

        @Test func anEmptyPoolRefusesAndLosesNothing() {
            Self.boot()
            let free = FrameTable.freeFrames
            #expect(ContiguousPool.alloc(257, alignLog2: 0) == nil && ContiguousPool.alloc(~0, alignLog2: 0) == nil && ContiguousPool.alloc(0, alignLog2: 0) == nil)
            #expect(ContiguousPool.alloc(1, alignLog2: 21) == nil && ContiguousPool.alloc(1, alignLog2: 63) == nil)     // past the pool's own alignment
            let a = ContiguousPool.alloc(128, alignLog2: 0)!, b = ContiguousPool.alloc(100, alignLog2: 0)!
            #expect(ContiguousPool.alloc(29, alignLog2: 0) == nil)                                 // 28 are free
            Self.giveBack(b, 100)
            #expect(ContiguousPool.alloc(128, alignLog2: 0) == b)
            Self.giveBack(a, 128); Self.giveBack(b, 128)
            #expect(!FrameTable.free(a) && !FrameTable.free(b + 127 * 4096))                       // twice
            #expect(FrameTable.freeFrames == free && FrameTable.balanced)
        }

        /// The list heads and the lock are in one page: a larger pool must not put a head on the lock, nor an order past the record's bits for it.
        @Test func theHeadsEndBeforeTheLock() {
            #expect(ContiguousPool.wHeads + ContiguousPool.maxOrder < ContiguousPool.wLock && ContiguousPool.maxOrder + 1 < 1 << 16)
        }

        /// The largest pool gives a block of every order, the largest included, and is one block again after each.
        @Test func everyOrderIsGivenAndJoinsUpAgain() throws {
            let whole: UInt64 = 1 << ContiguousPool.maxOrder
            Self.boot(freeMiB: 640, pool: whole)
            #expect(ContiguousPool.frames == whole && FrameTable.balanced)
            for k in 0...ContiguousPool.maxOrder {
                let run = try #require(ContiguousPool.alloc(1 << k, alignLog2: 12 + k))
                #expect(run & (4096 << k - 1) == 0 && ContiguousPool.freeFrames == whole - 1 << k)
                if k < ContiguousPool.maxOrder { #expect(ContiguousPool.alloc(whole, alignLog2: 0) == nil) }
                Self.giveBack(run, 1 << k)
                #expect(ContiguousPool.freeFrames == whole)
            }
            #expect(ContiguousPool.alloc(1, alignLog2: 13 + ContiguousPool.maxOrder) == nil)
            #expect(ContiguousPool.alloc(whole, alignLog2: 12 + ContiguousPool.maxOrder) == ContiguousPool.base && FrameTable.balanced)
        }

        /// Two 4K images at once with a driver's smaller runs before, between and after them; none touches another, and all of it joins up again.
        @Test func twoImagesOf4KAreHeldBesideSmallerRuns() throws {
            let whole: UInt64 = 1 << ContiguousPool.maxOrder, image: UInt64 = 8100
            Self.boot(freeMiB: 640, pool: whole)
            var held: [(run: UInt64, n: UInt64)] = []
            for n in [5, image, 64, 1, image, 256, 33, 512] as [UInt64] { held.append((try #require(ContiguousPool.alloc(n, alignLog2: 12)), n)) }
            let sorted = held.sorted { $0.run < $1.run }
            for i in 1..<sorted.count { #expect(sorted[i - 1].run + sorted[i - 1].n * 4096 <= sorted[i].run) }
            #expect(ContiguousPool.freeFrames == whole - held.reduce(0) { $0 + $1.n } && FrameTable.balanced)
            for i in [4, 0, 6, 1, 3, 7, 2, 5] { Self.giveBack(held[i].run, held[i].n) }
            #expect(ContiguousPool.alloc(whole, alignLog2: 0) == ContiguousPool.base && FrameTable.balanced)
        }

        /// Runs of many sizes, made and given back in a scrambled order, never overlap; when all are back the pool is one block again.
        @Test func scrambledRunsJoinUpAgain() {
            Self.boot()
            var seed: UInt64 = 12345, held: [(UInt64, UInt64)] = [], owned = Set<UInt64>()
            func next(_ n: UInt64) -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return (seed >> 33) % n }
            for _ in 0..<2000 {
                if next(2) == 0 || held.isEmpty {
                    let n = 1 + next(40), align = 12 + next(5)
                    guard let run = ContiguousPool.alloc(n, alignLog2: align) else { continue }
                    #expect(run & (1 << align - 1) == 0)
                    for i in 0..<n { #expect(owned.insert(run + i * 4096).inserted) }
                    held.append((run, n))
                } else {
                    let (run, n) = held.remove(at: Int(next(UInt64(held.count))))
                    for i in 0..<n { owned.remove(run + i * 4096) }
                    Self.giveBack(run, n)
                }
                #expect(ContiguousPool.freeFrames == 256 - UInt64(owned.count))
            }
            for (run, n) in held { Self.giveBack(run, n) }
            #expect(ContiguousPool.freeFrames == 256 && ContiguousPool.alloc(256, alignLog2: 20) == ContiguousPool.base)
        }

        /// The words a run's making and giving back read: the same on a machine with eight times the RAM, and few.
        @Test func aRunCostsTheSameWhateverTheRam() {
            func cost(freeMiB: UInt64) -> Int {
                Self.boot(freeMiB: freeMiB)
                let before = Crucible.reads
                let run = ContiguousPool.alloc(1, alignLog2: 0)!
                #expect(FrameTable.free(run))
                return Crucible.reads - before
            }
            let small = cost(freeMiB: 32), large = cost(freeMiB: 256)
            #expect(small == large && large < 1000)
        }

        // MARK: through the call

        static let contiguous: UInt64 = 16
        static func setup() -> (domain: UInt64, stream: UInt64, lease: UInt64) {
            let d = HardwareTests.setup(authority: Domain.authorityHardware | Domain.authorityMintExec, pool: 256)
            let lease = HardwareTests.call(.lease, 0).r1
            return (d, HardwareTests.call(.lease, 5, lease, 0x18).r1, lease)
        }

        @Test func theCallRefusesInOrder() {
            let (d, s, lease) = Self.setup()
            func made(_ pages: UInt64, _ flags: UInt64, _ stream: UInt64, _ align: UInt64) -> Status { HardwareTests.call(.memCreate, pages, flags, 9, 0, stream, align).status }
            for flags in [18, 20, 24, 17 + 2, 34, 36, 40, 50, 64] as [UInt64] { #expect(made(1, flags, s, 0) == .invalid) }
            #expect(made(1, 16, 0, 0) == .badHandle && made(0, 16, d, 1) == .badHandle)               // the handle before the arguments
            let weak = HardwareTests.call(.capCopy, s, UInt64(Rights.grant.bits)).r1
            #expect(made(1, 16, weak, 0) == .noRights)
            for align in [1, 11, 64, ~0] as [UInt64] { #expect(made(1, 16, s, align) == .invalid) }
            #expect(made(0, 16, s, 0) == .invalid)
            #expect(made(257, 16, s, 0) == .noMemory && made(~0, 16, s, 0) == .noMemory && made(1, 16, s, 21) == .noMemory)
            #expect(made(1, 16, s, 0) == .ok && made(1, 17, s, 12) == .ok && made(1, 16, s, 16) == .ok)
            _ = HardwareTests.call(.lease, 9, lease, 1)                                              // the lease ends, and its streams
            #expect(made(1, 16, s, 0) == .revoked)
        }

        /// Without bit 4 the arguments it brought are not read, and the memory is no frame of the pool's: a caller that knows none of them passes anything.
        @Test func aPlainMemoryIsStillPlain() {
            _ = Self.setup()
            let made = HardwareTests.call(.memCreate, 3, 0, 0, 0, 0xdead, 7), eager = HardwareTests.call(.memCreate, 3, 1, 0, 0, 0xdead, 7)
            #expect(made.status == .ok && eager.status == .ok && ContiguousPool.freeFrames == 256)
            #expect(HardwareTests.call(.capInfo, made.r1).r3 == 3)
        }

        /// A run is one run by the addresses ATTACH lists. It outlives its maker while another domain, a mapping or a stream has it (01 section 5),
        /// and its frames are the pool's again after the last of them.
        @Test func aRunLivesUntilItsLastHolderLetsGo() throws {
            typealias L = LastReferenceTests
            _ = KernelTests.boot(pool: 256)
            let driver = L.domain(), other = L.domain()
            Domain.setAuthority(driver.rec, Domain.authorityHardware)
            func call(_ n: Call, _ a: UInt64...) -> SyscallResult {
                let p = a + [UInt64](repeating: 0, count: 6 - a.count)
                return Syscall.dispatch(table: driver.table, arena: { Kernel.arena($0) }, number: UInt64(n.rawValue), p[0], p[1], p[2], p[3], p[4], p[5], domain: driver.rec)
            }
            func header(_ h: UInt64) throws -> UInt32 { MemoryObject.header(Arena.data(Kernel.arena(.memory), try #require(L.index(driver, h, .memory)))) }
            let rw = Access(bits: 3)
            let s = call(.lease, 5, call(.lease, 0).r1, 0x18).r1
            let (ls, out) = Domain.map(driver.rec, header: try header(call(.memCreate, 1, 1).r1), objectPages: 1, offset: 0, pages: 1, hint: 0, access: rw, ceiling: rw, eager: false)
            let made = call(.memCreate, 6, Self.contiguous, 0, 0, s, 15), m = made.r1
            #expect(ls == .ok && made.status == .ok && call(.capInfo, m).r3 == 6 | 4 << 60)
            let (ms, at) = Domain.map(driver.rec, header: try header(m), objectPages: 6, offset: 0, pages: 6, hint: 0, access: rw, ceiling: rw, eager: false)
            #expect(ms == .ok && Domain.fault(driver.rec, at + 5 * 4096, want: .write))
            #expect(call(.lease, 6, s, m, 0, 6 * 4096, out).r1 == 6)
            let list = try #require(Crucible.translate(Domain.root(driver.rec), out)).pa, run = Crucible.readWord(list)
            #expect(run & 0x7fff == 0)
            for i in 0..<6 as Range<UInt64> { #expect(Crucible.readWord(list + i * 8) == run + i * 4096) }
            #expect(try #require(Crucible.translate(Domain.root(driver.rec), at + 5 * 4096)).pa == run + 5 * 4096)
            let theirs = L.give(driver, m, L.all, to: other)
            #expect(call(.capClose, m).status == .ok && ContiguousPool.freeFrames == 250)
            #expect(CapTable.close(other.table, Handle(raw: theirs)) == .ok && ContiguousPool.freeFrames == 250)      // mapped and attached still
            #expect(Domain.unmap(driver.rec, va: at, pages: 6) == .ok && ContiguousPool.freeFrames == 250)                  // attached still
            #expect(call(.lease, 15, s).status == .ok && ContiguousPool.freeFrames == 256)
            // And with nobody else holding it, a run ends with its maker.
            let again = call(.lease, 5, call(.lease, 0).r1, 0x18).r1
            #expect(call(.memCreate, 100, Self.contiguous, 0, 0, again, 0).status == .ok && ContiguousPool.freeFrames == 156)
            Domain.kill(driver.rec, code: 1)
            #expect(ContiguousPool.freeFrames == 256 && FrameTable.balanced)
        }

        /// The other frames run out while the memory is being made: everything goes back.
        @Test func aRunWithNoFrameForItsIndexGoesBack() {
            let (_, s, _) = Self.setup()
            var last: [UInt64] = []
            while let f = FrameTable.alloc() { last.append(f) }
            for spare in 0..<3 {
                #expect(HardwareTests.call(.memCreate, 200, Self.contiguous, 0, 0, s, 0).status == (spare == 2 ? .ok : .noMemory))
                #expect(ContiguousPool.freeFrames == (spare == 2 ? 56 : 256))
                FrameTable.free(last.removeLast())
            }
            #expect(FrameTable.balanced)
        }
    }
}
