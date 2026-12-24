// [BM] How often every core is made to drop its translations (`Crucible.settle`; on amd64 an interrupt to each and a wait for all): once for the pages of
// a mapping that one hold of the lock takes, not once a page, always before a frame may be anyone else's, and never for a domain that is being reaped.
// And what the end of a domain that did nothing looks at: no thread, and no object.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct SettleTests {
        typealias L = LastReferenceTests

        /// `pages` pages of a new Memory, mapped in a new domain and all there.
        static func mapped(_ pages: UInt64) throws -> (dom: L.Dom, va: UInt64) {
            let d = L.domain(), made = try #require(MemoryObject.create(Kernel.arena(.memory), pages: pages, eager: false))
            let h = MemoryObject.header(Arena.data(Kernel.arena(.memory), made.index))
            let (st, va) = Domain.map(d.rec, header: h, objectPages: pages, offset: 0, pages: pages, hint: 0, access: Access(bits: 3), ceiling: Access(bits: 3), eager: false)
            #expect(st == .ok)
            for p in 0..<pages { #expect(Domain.fault(d.rec, va + p * 4096, want: .write)) }
            return (d, va)
        }

        @Test func anUnmapSettlesOnceForAHoldAndBeforeAnyFrameIsLetGo() throws {
            _ = KernelTests.boot()
            let (d, va) = try Self.mapped(100)
            let frames = (0..<100).map { UInt32(Crucible.translate(Domain.root(d.rec), va + UInt64($0) * 4096)!.pa >> 12) }
            Crucible.settles = 0
            var early = 0, still = 0
            Crucible.atSettle = {
                for (p, f) in frames.enumerated() {
                    let there = Crucible.translate(Domain.root(d.rec), va + UInt64(p) * 4096) != nil
                    if there { still += 1 }
                    if CoreFrames.mapRefs(f) == 0, p >= (Crucible.settles - 1) * 64 { early += 1 }          // let go before its own settle
                }
            }
            defer { Crucible.atSettle = nil }
            #expect(Domain.unmap(d.rec, va: va, pages: 100) == .ok)
            #expect(Crucible.settles == 2 && early == 0 && still == 36)                             // 64 pages a hold
            #expect(frames.allSatisfy { CoreFrames.mapRefs($0) == 0 })
        }

        @Test func aProtectSettlesOnceForAHoldAndNotForPagesThatAreNotThere() throws {
            _ = KernelTests.boot()
            let (d, va) = try Self.mapped(64)
            Crucible.settles = 0
            #expect(Domain.protect(d.rec, va: va, pages: 64, access: .read) == .ok && Crucible.settles == 1)
            #expect(Crucible.translate(Domain.root(d.rec), va + 63 * 4096)?.access.canWrite == false)
            let e = L.domain(), made = try #require(MemoryObject.create(Kernel.arena(.memory), pages: 8, eager: false))
            let h = MemoryObject.header(Arena.data(Kernel.arena(.memory), made.index))
            let (_, at) = Domain.map(e.rec, header: h, objectPages: 8, offset: 0, pages: 8, hint: 0, access: Access(bits: 3), ceiling: Access(bits: 3), eager: false)
            Crucible.settles = 0
            #expect(Domain.protect(e.rec, va: at, pages: 8, access: .read) == .ok && Domain.unmap(e.rec, va: at, pages: 8) == .ok)
            #expect(Crucible.settles == 0)
        }

        @Test func aReapAsksNoCore() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let (d, va) = try Self.mapped(100)
            let frame = UInt32(Crucible.translate(Domain.root(d.rec), va)!.pa >> 12)
            Crucible.settles = 0
            Domain.kill(d.rec, code: 1)
            #expect(Domain.state(d.rec) == 3 && Crucible.settles == 0 && CoreFrames.mapRefs(frame) == 0 && Crucible.rootsFreedInUse == 0)
        }
    }
}
