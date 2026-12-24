// [BM] A stream's attachments (core/Streams.swift): counted page by page whatever the calls were, one record a run, 2048 of them; and everything given
// back, however they go.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct StreamsTests {
        typealias H = HardwareTests

        /// A stream of its own, and memories to attach: resizable ones, so that what keeps them is counted.
        static func world(_ memories: Int, pages: UInt64) throws -> (s: UInt64, headers: [UInt32]) {
            let (arena, _) = DomainTests.world()
            let headers = (0..<memories).map { _ in
                MemoryObject.header(Arena.data(arena, MemoryObject.createFlagged(arena, pages: pages, maxPages: pages, flags: MemoryObject.flagResizable, pager: nil, owner: 0)!.index))
            }
            return (try #require(Streams.create(requester: 8)), headers)
        }
        static func attach(_ s: UInt64, _ h: UInt32, _ first: UInt64, _ pages: UInt64) -> Status { Streams.attach(s, header: h, first: first, pages: pages, reach: Streams.reach(s)) }
        static func detach(_ s: UInt64, _ h: UInt32, _ first: UInt64, _ pages: UInt64) -> Status { Streams.detach(s, header: h, first: first, pages: pages) }

        @Test func aBufferIsOneRecordHoweverManyCallsItTook() throws {
            let (s, h) = try Self.world(2, pages: 4096), free = FrameTable.freeFrames
            for i in 0..<8 as Range<UInt64> { #expect(Self.attach(s, h[0], i * 512, 512) == .ok) }
            #expect(Streams.records(s) == 1 && MemoryObject.attachments(h[0]) == 1)
            #expect(Self.attach(s, h[1], 0, 512) == .ok && Streams.records(s) == 2)                     // another memory's page 0 is no continuation
            for i in 0..<8 as Range<UInt64> { #expect(Self.attach(s, h[0], i * 512, 512) == .ok) }       // the same buffer again: counted twice
            #expect(Streams.records(s) == 2)
            for i in 0..<8 as Range<UInt64> { #expect(Self.detach(s, h[0], i * 512, 512) == .ok) }
            #expect(Streams.records(s) == 2 && MemoryObject.attachments(h[0]) == 1)                      // it is still attached once
            #expect(MemoryObject.resize(h[0], to: 1).status == .busy)
            for i in 0..<8 as Range<UInt64> { #expect(Self.detach(s, h[0], i * 512, 512) == .ok) }
            #expect(Streams.records(s) == 1 && MemoryObject.attachments(h[0]) == 0 && MemoryObject.resize(h[0], to: 1).status == .ok)
            #expect(Self.detach(s, h[0], 0, 512) == .invalid)
            #expect(Self.detach(s, h[1], 0, 512) == .ok && Streams.records(s) == 0 && FrameTable.freeFrames == free)
        }

        /// The edges of a run cut in two, from each side: what is left is what was not named, and a range with a hole is refused whole.
        @Test func aPartIsLetGoAndNothingElse() throws {
            let (s, h) = try Self.world(1, pages: 100), m = h[0]
            #expect(Self.attach(s, m, 10, 40) == .ok)
            #expect(Self.detach(s, m, 9, 5) == .invalid && Self.detach(s, m, 45, 6) == .invalid && Self.detach(s, m, 50, 1) == .invalid && Streams.records(s) == 1)
            #expect(Self.detach(s, m, 20, 10) == .ok && Streams.records(s) == 2)                         // 10..<20, 30..<50
            #expect(Self.detach(s, m, 19, 2) == .invalid && Self.detach(s, m, 10, 40) == .invalid && Self.detach(s, m, 29, 1) == .invalid)
            #expect(Self.attach(s, m, 15, 20) == .ok && Streams.records(s) == 5)                         // once, twice, once, twice, once
            #expect(Self.detach(s, m, 10, 40) == .ok && Streams.records(s) == 2)                         // 15..<20 and 30..<35 are left
            #expect(Self.detach(s, m, 15, 6) == .invalid && Self.detach(s, m, 15, 5) == .ok && Self.detach(s, m, 34, 1) == .ok && Self.detach(s, m, 30, 4) == .ok)
            #expect(Streams.records(s) == 0 && MemoryObject.attachments(m) == 0)
        }

        @Test(arguments: 1...8 as ClosedRange<UInt64>) func anyOrderCountsEachPageAsAPlainTableDoes(seed: UInt64) throws {
            let n = 300, (s, h) = try Self.world(3, pages: UInt64(n))
            let free = FrameTable.freeFrames
            var x = seed &* 0x9e37_79b9_7f4a_7c15 | 1
            func random(_ n: UInt64) -> UInt64 { x ^= x << 13; x ^= x >> 7; x ^= x << 17; return x % n }
            var table = [[Int]](repeating: [Int](repeating: 0, count: n), count: 3), bad = 0
            func runs(_ t: [Int]) -> Int { (0..<n).count { t[$0] != 0 && ($0 == 0 || t[$0 - 1] != t[$0]) } }
            for step in 0..<4000 where bad == 0 {
                let k = Int(random(3)), first = Int(random(UInt64(n))), pages = 1 + Int(random(UInt64(min(n - first, step % 5 == 0 ? 300 : 12))))
                if random(2) == 0 {
                    if Self.attach(s, h[k], UInt64(first), UInt64(pages)) != .ok { bad += 1 }
                    for p in first..<first + pages { table[k][p] += 1 }
                } else {
                    let whole = table[k][first..<first + pages].allSatisfy { $0 > 0 }
                    if Self.detach(s, h[k], UInt64(first), UInt64(pages)) != (whole ? .ok : .invalid) { bad += 1 }
                    if whole { for p in first..<first + pages { table[k][p] -= 1 } }
                }
                let want = table.map(runs)
                if Streams.records(s) != UInt64(want.reduce(0, +)) || MemoryObject.attachments(h[k]) != UInt64(want[k]) { bad += 1 }
            }
            #expect(bad == 0)
            for k in 0..<3 { for p in 0..<n { while table[k][p] > 0 { if Self.detach(s, h[k], UInt64(p), 1) != .ok { bad += 1 }; table[k][p] -= 1 } } }
            #expect(bad == 0 && Streams.records(s) == 0)
            Streams.close(s)
            #expect(FrameTable.freeFrames == free + 1 && FrameTable.balanced)
        }

        /// 2048 records, and no more; what needs none still works, and a refused attach leaves no trace. A stream's end lets go of all of them.
        @Test func theLastRecordAndOneMore() throws {
            let (s, h) = try Self.world(2, pages: 8000), free = FrameTable.freeFrames
            var k: UInt64 = 0
            while k < 2048 { if Self.attach(s, h[0], k * 2, 1) != .ok { break }; k += 1 }
            #expect(k == 2048 && Streams.records(s) == 2048 && MemoryObject.attachments(h[0]) == 2048)
            #expect(Self.attach(s, h[1], 0, 1) == .limit && Self.attach(s, h[0], 5000, 1) == .limit && MemoryObject.attachments(h[1]) == 0)
            #expect(Self.attach(s, h[0], 4001, 6) == .limit && Streams.records(s) == 2048 && Self.detach(s, h[0], 4001, 1) == .invalid)   // over two runs and the holes by them
            #expect(Self.attach(s, h[0], 4095, 100) == .ok && Streams.records(s) == 2048)                // it goes on from the last
            #expect(Self.attach(s, h[0], 4000, 1) == .ok && Streams.records(s) == 2048)                  // counted twice
            #expect(Self.detach(s, h[0], 4100, 10) == .ok && Streams.records(s) == 2049)                 // a detach may leave two ends all the same
            #expect(Self.attach(s, h[0], 6000, 1) == .limit)
            #expect(Self.detach(s, h[0], 0, 1) == .ok && Self.detach(s, h[0], 2, 1) == .ok && Self.attach(s, h[1], 0, 1) == .ok)
            Streams.close(s)
            #expect(MemoryObject.attachments(h[0]) == 0 && MemoryObject.attachments(h[1]) == 0 && FrameTable.freeFrames == free + 1 && FrameTable.balanced)
        }

        /// With no frame for a new chunk an attach is refused and changes nothing, and everything can still be detached.
        @Test func withNoFrameAnAttachIsRefusedAndADetachIsNot() throws {
            let (s, h) = try Self.world(1, pages: 2000)
            for k in 0..<128 as Range<UInt64> { #expect(Self.attach(s, h[0], k * 4, 2) == .ok) }
            var held: [UInt64] = []
            while let f = FrameTable.alloc() { held.append(f) }
            #expect(Self.attach(s, h[0], 1000, 1) == .noMemory && Self.attach(s, h[0], 4, 6) == .noMemory && Streams.records(s) == 128)
            for k in 0..<128 as Range<UInt64> { #expect(Self.detach(s, h[0], k * 4 + k % 2, 1) == .ok && Self.detach(s, h[0], k * 4 + (k + 1) % 2, 1) == .ok) }
            #expect(Streams.records(s) == 0 && MemoryObject.attachments(h[0]) == 0)
            for f in held { FrameTable.free(f) }
        }

        /// A stream with hundreds of attachments ends with its lease on one core as the other attaches and detaches: each call is answered or refused, and
        /// then nothing is kept and every frame is back.
        @Test func aFullStreamsEndMeetsAttachesOnTwoCores() throws {
            let d = H.setup(authority: Domain.authorityHardware)
            _ = d
            let m = H.call(.memCreate, 1200, 4, 1200).r1
            guard case .entry(let e) = CapTable.find(H.table, Handle(raw: m), kind: .memory, need: Rights(bits: 0)) else { Issue.record("no memory"); return }
            let header = MemoryObject.header(Arena.data(H.arena(.memory), e.index))
            let b = H.call(.memCreate, 1, 1).r1, out = H.call(.vmMap, d, b, 0, 4096, 0, 3).r1
            for p in 0..<1200 as Range<UInt64> { _ = MemoryObject.fill(header, p) }
            #expect(Domain.fault(H.rec, out, want: .write))
            Cores.touchFreeFrames()
            let odd = Cores.meet + 80
            Crucible.writeWord(odd, 0)
            var rounds = 0, bad = 0
            while rounds < 30, bad == 0 {
                let free = FrameTable.freeFrames
                let lease = H.call(.lease, 0).r1, stream = H.call(.lease, 5, lease, 8).r1
                for k in 0..<400 as Range<UInt64> where H.call(.lease, 6, stream, m, k * 3 * 4096, 4096, out).status != .ok { bad += 1 }
                if MemoryObject.attachments(header) != 400 { bad += 1 }
                Cores.two { k in
                    if k == 1 { var n = 0; while n < rounds * 20 { Cores.count(Cores.meet + 72); n += 1 }; _ = H.call(.lease, 9, lease, 1); return }
                    for p in 0..<60 as Range<UInt64> {
                        let on = H.call(.lease, 6, stream, m, (p * 3 + 1) * 4096, 4096, out).status, off = H.call(.lease, 7, stream, m, p * 3 * 4096, 4096).status
                        if on != .ok && on != .revoked || off != .ok && off != .revoked { Cores.count(odd) }
                    }
                }
                if MemoryObject.attachments(header) != 0 || H.call(.lease, 6, stream, m, 0, 4096, out).status != .revoked { bad += 1 }
                let l = try H.object(lease, .lease)
                _ = H.call(.capClose, stream); _ = H.call(.capClose, lease)
                Arena.destroy(H.arena(.lease), l.index, generation: l.generation)
                if FrameTable.freeFrames != free { bad += 1 }
                rounds += 1
            }
            #expect(bad == 0 && rounds == 30 && Cores.read(odd) == 0)
        }
    }
}
