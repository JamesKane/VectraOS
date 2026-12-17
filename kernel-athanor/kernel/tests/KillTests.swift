// [BM] domain_create, domain_kill and domain_info on the host: a child domain with one thread that makes objects and sleeps, killed by the
// server thread of the IpcTests world. Everything the child made dies with it; a thread asleep, queued or running ends once.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct KillTests {
        struct Child { var domain: UInt64, handle: UInt64, thread: UInt64, frame: UInt64, core: Int, rec: UInt64 }

        static func s(_ w: IpcTests.World, _ n: Call, _ a: UInt64...) -> UInt64 {
            Crucible.hostCore = 0
            KernelTests.call(w.fs, n, a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 0, a.count > 2 ? a[2] : 0, a.count > 3 ? a[3] : 0, a.count > 4 ? a[4] : 0, a.count > 5 ? a[5] : 0)
            _ = Kernel.enter(core: 0, cause: .call, frame: w.fs)
            return Crucible.readWord(w.fs)
        }
        static func r1(_ w: IpcTests.World) -> UInt64 { Crucible.readWord(w.fs + 8) }

        /// A child domain with one thread, started, running on its core (its first instruction not yet run).
        static func child(_ w: IpcTests.World) -> Child {
            #expect(s(w, .domainCreate) == 0); let hc = r1(w)
            #expect(s(w, .schedCreate, 0, 5, 4, 0, 0) == 0); let hs = r1(w)
            #expect(s(w, .threadCreate, hc, hs, 0x10000, 0x20000, 0) == 0); let ht = r1(w)
            #expect(s(w, .threadStart, ht) == 0)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: hc), kind: .domain, need: Rights(bits: 0)),
                  case .entry(let te) = CapTable.find(Domain.capTable(w.dom), Handle(raw: ht), kind: .thread, need: Rights(bits: 0)) else { Issue.record("handles"); return Child(domain: 0, handle: 0, thread: 0, frame: 0, core: 0, rec: 0) }
            let rec = Arena.data(Kernel.arena(.domain), e.index), t = Arena.data(Kernel.arena(.thread), te.index)
            let c = Thread.lastCore(t), f = FrameTable.alloc()!
            Crucible.hostCore = c
            #expect(Kernel.begin(core: c, frame: f) == .resume)
            return Child(domain: e.index, handle: hc, thread: t, frame: f, core: c, rec: rec)
        }
        static func inChild(_ k: Child, _ n: Call, _ a: UInt64...) -> Resume {
            Crucible.hostCore = k.core
            KernelTests.call(k.frame, n, a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 0, a.count > 2 ? a[2] : 0, a.count > 3 ? a[3] : 0, a.count > 4 ? a[4] : 0, a.count > 5 ? a[5] : 0)
            return Kernel.enter(core: k.core, cause: .call, frame: k.frame)
        }
        static func info(_ w: IpcTests.World, _ k: Child) -> (state: UInt64, code: UInt64, live: UInt64) {
            #expect(s(w, .domainInfo, k.handle) == 0)
            return (r1(w), Crucible.readWord(w.fs + 16), Crucible.readWord(w.fs + 24))
        }

        @Test func aSleepingThreadsDomainDiesWithItsObjects() throws {
            let w = IpcTests.world()
            let k = Self.child(w)
            #expect(Self.info(w, k) == (0, 0, 1))
            #expect(Self.inChild(k, .signalCreate) == .resume); let sig = Crucible.readWord(k.frame + 8)
            #expect(Self.inChild(k, .signalWait, sig, 1, 0) == .idle && Thread.state(k.thread) == .blocked)
            let signals = Kernel.arena(.signal)
            var owned: UInt64 = 0, i: UInt64 = 0
            while i < Arena.capacity(signals) { if !Arena.isFree(signals, i), Arena.owner(signals, i) == k.domain + 1 { owned += 1 }; i += 1 }
            #expect(owned == 1)
            let free0 = FrameTable.freeFrames
            #expect(Self.s(w, .domainKill, k.handle, 7) == 0)
            #expect(Self.info(w, k).state == 1 || Self.info(w, k).state == 2)
            Crucible.hostCore = k.core
            #expect(Kernel.begin(core: k.core, frame: k.frame) == .idle)                           // the killed thread is discarded; nothing else runs
            #expect(Self.info(w, k) == (2, 7, 0))
            i = 0; owned = 0
            while i < Arena.capacity(signals) { if !Arena.isFree(signals, i), Arena.owner(signals, i) == k.domain + 1 { owned += 1 }; i += 1 }
            #expect(owned == 0)
            #expect(FrameTable.freeFrames > free0)                                                   // the thread, the signal, the page tables
            #expect(Self.s(w, .domainKill, k.handle, 9) == 0 && Self.info(w, k).code == 7)           // a second kill changes nothing
            #expect(Self.s(w, .threadCreate, k.handle, 0, 0x10000, 0x20000, 0) != 0)                 // and a dead domain makes no thread
        }

        @Test func aRunningThreadIsKickedAndEndsAtItsNextEntry() throws {
            let w = IpcTests.world()
            let k = Self.child(w)
            Crucible.kicks = []
            #expect(Self.s(w, .domainKill, k.handle, 3) == 0)
            #expect(Crucible.kicks.contains(k.core) && Self.info(w, k).state == 1)                   // dying: its thread has not entered yet
            Crucible.hostCore = k.core
            #expect(Kernel.enter(core: k.core, cause: .tick, frame: k.frame) == .idle)
            #expect(Self.info(w, k) == (2, 3, 0))
        }

        @Test func aCallATakenByAServerEndsRevokedWhenItsCallerDies() throws {
            let w = IpcTests.world()
            let k = Self.child(w)
            // the child gets a badge to the world's endpoint, by a copy into its table
            #expect(Self.s(w, .capCopy, w.badge, UInt64(Rights.call.bits | Rights.grant.bits), k.handle) == 0)
            let hb = Self.r1(w)
            #expect(Self.inChild(k, .ipcCall, hb, w.base, 0, 5, 0) == .idle)
            #expect(Self.s(w, .ipcRecv, w.endpoint, w.base + 0x400, 8) == 0); let token = Self.r1(w)             // the server holds the call
            #expect(Self.s(w, .domainKill, k.handle, 1) == 0)
            Crucible.hostCore = k.core
            _ = Kernel.begin(core: k.core, frame: k.frame)
            #expect(Self.info(w, k).state == 2)
            #expect(Self.s(w, .ipcReply, token, w.base, 0, 0) == UInt64(Status.revoked.rawValue))
        }

        @Test func aServerThatDiesCancelsTheCallsItHolds() throws {
            let w = IpcTests.world()
            let k = Self.child(w)
            #expect(Self.s(w, .endpointCreate) == 0); let ep = Self.r1(w)
            #expect(Self.s(w, .badgeMint, ep, 4) == 0); let hb = Self.r1(w)
            #expect(Self.s(w, .capCopy, ep, UInt64(Rights.reply.bits | Rights.grant.bits), k.handle) == 0); let ce = Self.r1(w)
            #expect(Self.inChild(k, .ipcRecv, ce, w.base, 0) == .idle)                                    // the child serves
            #expect(Self.s(w, .ipcCall, hb, w.base, 0, 5, 0) != 99)                                       // the world's thread calls and sleeps
            Crucible.hostCore = k.core
            #expect(Kernel.begin(core: k.core, frame: k.frame) == .resume)                                // the child woke with the call
            #expect(Thread.state(w.server) == .blocked)
            #expect(IpcTests.client(w, .domainKill, k.handle, 1) == .resume && Crucible.readWord(w.fc) == 0)       // the other thread of the world kills it
            #expect(Kernel.enter(core: k.core, cause: .tick, frame: k.frame) == .idle)                    // it ends; the domain is reaped; its token is closed
            #expect(Thread.state(w.server) == .ready)
            #expect(Crucible.readWord(Thread.registers(w.server)) == UInt64(Status.canceled.rawValue))
        }

        @Test func aCapabilityCopiedIntoAnotherDomainNeedsItsManageRight() throws {
            let w = IpcTests.world()
            let k = Self.child(w)
            #expect(Self.s(w, .capAttenuate, k.handle, UInt64(Rights.inspect.bits)) == 0)
            #expect(Self.s(w, .capCopy, w.badge, UInt64(Rights.call.bits), k.handle) == UInt64(Status.noRights.rawValue))
        }
    }
}
