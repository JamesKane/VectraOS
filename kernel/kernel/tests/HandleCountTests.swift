// [BM] An object that counts its handles (Memory and Signal, in a table marked for it) ends at the last one closed (design 01 section 5), and
// nothing else ends it: a copy keeps it, a stale count never frees it twice, and a table that is not marked leaves objects to their domain.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct HandleCountTests {
        static func s(_ w: IpcTests.World, _ n: Call, _ a: UInt64...) -> UInt64 {
            Crucible.hostCore = 0
            KernelTests.call(w.fs, n, a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 0, a.count > 2 ? a[2] : 0, a.count > 3 ? a[3] : 0, 0, 0)
            _ = Kernel.enter(core: 0, cause: .call, frame: w.fs)
            return Crucible.readWord(w.fs)
        }
        static func r1(_ w: IpcTests.World) -> UInt64 { Crucible.readWord(w.fs + 8) }
        static func live(_ kind: Kind) -> Int {
            let base = Kernel.arena(kind)
            var n = 0, i: UInt64 = 0
            while i < Arena.capacity(base) { if !Arena.isFree(base, i) { n += 1 }; i += 1 }
            return n
        }

        @Test func theLastHandleClosedEndsASignal() throws {
            let w = IpcTests.world()
            CapTable.setCounting(Domain.capTable(w.dom), true)
            let before = Self.live(.signal)
            #expect(Self.s(w, .signalCreate) == 0); let a = Self.r1(w)
            #expect(Self.live(.signal) == before + 1)
            #expect(Self.s(w, .capInfo, a) == 0); let rights = Crucible.readWord(w.fs + 16)
            #expect(Self.s(w, .capCopy, a, rights) == 0); let b = Self.r1(w)
            #expect(Self.s(w, .capClose, a) == 0)
            #expect(Self.live(.signal) == before + 1)                  // the copy keeps it
            #expect(Self.s(w, .capClose, b) == 0)
            #expect(Self.live(.signal) == before)                      // the last one ends it
            #expect(Self.s(w, .signalRaise, b, 1) != 0)                // and the handle is dead
        }

        @Test func aMemoryEndsTheSameWayAndAnUnmarkedTableLeavesItToTheDomain() throws {
            let w = IpcTests.world()
            let before = Self.live(.memory)
            #expect(Self.s(w, .memCreate, 1, 0) == 0); let plain = Self.r1(w)
            #expect(Self.s(w, .capClose, plain) == 0)
            #expect(Self.live(.memory) == before + 1)                  // not counted: it lives until its domain ends
            CapTable.setCounting(Domain.capTable(w.dom), true)
            #expect(Self.s(w, .memCreate, 1, 0) == 0); let counted = Self.r1(w)
            #expect(Self.live(.memory) == before + 2)
            #expect(Self.s(w, .capClose, counted) == 0)
            #expect(Self.live(.memory) == before + 1)
        }

        /// A program that starts others for as long as it runs: an ended domain's slot goes with the last handle to it, and one whose handles
        /// were closed while it ran goes as it ends. While a handle is left the end can still be read.
        @Test func anEndedDomainsSlotGoesWithItsLastHandle() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let maker = LastReferenceTests.domain(), before = Self.live(.domain), threads = Self.live(.thread)
            for closedFirst in [false, true] {
                let c = try ReapTests.child(of: maker)
                if closedFirst { #expect(CapTable.close(maker.table, Handle(raw: c.handle)) == .ok) }
                #expect(Self.live(.domain) == before + 1 && Domain.state(c.rec) == 0)                        // no closing ends one that lives
                Domain.kill(c.rec, code: 5)
                #expect(Scheduler.pickNext(0) == nil)
                if !closedFirst {
                    #expect(Self.live(.domain) == before + 1)
                    let info = LastReferenceTests.call(maker, .domainInfo, c.handle)
                    #expect(info.status == .ok && info.r1 == 2 && info.r2 == 5)
                    #expect(CapTable.close(maker.table, Handle(raw: c.handle)) == .ok)
                }
                #expect(Self.live(.domain) == before && Self.live(.thread) == threads)
            }
            // More than the arena holds, one after another.
            for _ in 0..<600 {
                let d = LastReferenceTests.call(maker, .domainCreate)
                guard d.status == .ok else { Issue.record("refused with \(d.status)"); break }
                _ = LastReferenceTests.call(maker, .domainKill, d.r1, 1)
                #expect(CapTable.close(maker.table, Handle(raw: d.r1)) == .ok)
            }
            #expect(Self.live(.domain) == before)
        }

        /// The same for a thread, its end and the last closing on two cores at once: the slot goes once, whichever is last.
        @Test func aThreadsEndAndItsLastClosingOnTwoCoresFreeItsSlotOnce() throws {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let d = LastReferenceTests.domain()
            Domain.threadAdded(d.rec)                                                           // one of its own, so it is never without
            let ctx = SchedContext.create(kind: .fixed, priority: 5, quantum: 2, budget: 0, period: 0)!
            let before = Self.live(.thread)
            Cores.touchFreeFrames()
            var bad = 0
            for _ in 0..<600 {
                guard let t = Thread.create(domain: d.rec, sched: ctx, entry: 0x10000, sp: 0, arg: 0, core: 0) else { bad += 1; break }
                let made = Syscall.admit(d.table, { Kernel.arena($0) }, t, into: d.rec)
                guard made.status == .ok else { bad += 1; break }
                Cores.two { k in
                    if k == 0 { _ = CapTable.close(d.table, Handle(raw: made.r1)) } else { Thread.setState(t, .exited); Threads.ended(t) }
                }
                if Self.live(.thread) != before || FrameTable.state(of: t) != .free { bad += 1 }
            }
            #expect(bad == 0)
        }
    }
}
