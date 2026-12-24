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

        /// A reap that is claimed and not done yet: whoever asks is told the domain is dying, and who watches it is told nothing, also one that
        /// begins to watch only now. When it is done both hear.
        @Test func aDomainIsDeadOnlyOnceItsReapIsDone() throws {
            let w = IpcTests.world()
            let k = Self.child(w), set = WaitSetTests.create(w), late = WaitSetTests.create(w)
            #expect(Self.s(w, .memCreate, 2, 1) == 0); let m = Self.r1(w)
            #expect(Self.s(w, .vmMap, k.handle, m, 0, 8192, 0, 3) == 0)
            let at = Self.r1(w)
            for p in 0..<2 as Range<UInt64> { #expect(Domain.fault(k.rec, at + p * 4096, want: .write)) }
            #expect(WaitSetTests.watch(w, set, k.handle, 1, 5) == 0)
            #expect(Self.inChild(k, .signalCreate) == .resume)
            func quiet(_ s: UInt64) -> Bool { WaitSetTests.wait(w, s, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.wouldBlock.rawValue) }
            #expect(quiet(set))
            var looked = false
            unsafe Crucible.duringUnmap = {                                                 // the reap has begun, and is at the first page
                looked = true
                #expect(Domain.state(k.rec) == 2)
                let i = Self.info(w, k)
                #expect(i.state == 1 && i.live == 0)
                #expect(quiet(set))
                #expect(WaitSetTests.watch(w, late, k.handle, 1, 6) == 0 && quiet(late))
            }
            #expect(Self.s(w, .domainKill, k.handle, 7) == 0)
            Crucible.hostCore = k.core
            #expect(Kernel.enter(core: k.core, cause: .tick, frame: k.frame) == .idle)       // its thread ends, the last: the reap
            #expect(looked && Domain.state(k.rec) == 3)
            #expect(Self.info(w, k) == (2, 7, 0))
            for (s, cookie) in [(set, 5), (late, 6)] as [(UInt64, UInt64)] {
                #expect(WaitSetTests.wait(w, s, 1) == .resume && Crucible.readWord(w.fc) == 0 && WaitSetTests.events(w, 1)[0][0] == cookie)
            }
            Domain.reap(k.rec)                                                              // a claim that comes late changes nothing
            #expect(Self.info(w, k) == (2, 7, 0))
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

        /// thread_create on one core while domain_kill ends the domain on another: whatever the interleaving, every thread made ends with
        /// the domain, and the domain is reaped (none is left counted, none runs in a dead domain).
        @Test func aThreadMadeWhileItsDomainIsKilledEndsWithIt() throws {
            let w = IpcTests.world()
            #expect(Self.s(w, .schedCreate, 0, 5, 4, 0, 0) == 0); let hs = Self.r1(w)
            let table = Domain.capTable(w.dom)
            let made = FrameTable.alloc()!                                       // word 0 how many so far (bit 63: done), then the handles
            let done: UInt64 = 1 << 63
            Cores.touchFreeFrames()
            var rounds = 0, bad = 0
            while rounds < 100 {
                #expect(Self.s(w, .domainCreate) == 0); let hc = Self.r1(w)
                guard case .entry(let e) = CapTable.find(table, Handle(raw: hc), kind: .domain, need: Rights(bits: 0)) else { bad += 1; break }
                let rec = Arena.data(Kernel.arena(.domain), e.index)
                Crucible.writeWord(made, 0)
                Cores.two { k in
                    if k == 1 {                                                  // the killer lets the maker make a few first, a different number each round
                        while Cores.read(made) & done == 0, Cores.read(made) < UInt64(rounds % 16) {}
                        Domain.kill(rec, code: 5); return
                    }
                    var n: UInt64 = 0
                    while n < 64 {
                        let r = Syscall.threadCreate(table, { Kernel.arena($0) }, hc, hs, entry: 0x10000, sp: 0x20000, arg: 0, tls: 0)
                        guard r.status == .ok else { break }
                        Crucible.writeWord(made + (n + 1) * 8, r.r1); n += 1
                        unsafe NativeWorld.store(Crucible.pointer(made), n, .seqCst)
                    }
                    unsafe NativeWorld.store(Crucible.pointer(made), n | done, .seqCst)
                }
                if Domain.state(rec) != 3 || Domain.liveThreads(rec) != 0 { bad += 1; break }
                var i: UInt64 = 0
                while i < Crucible.readWord(made) & ~done {
                    let h = Handle(raw: Crucible.readWord(made + (i + 1) * 8))
                    guard case .entry(let te) = CapTable.find(table, h, kind: .thread, need: Rights(bits: 0)) else { bad += 1; break }
                    if Thread.state(Arena.data(Kernel.arena(.thread), te.index)) != .exited { bad += 1 }
                    _ = CapTable.close(table, h); Arena.destroy(Kernel.arena(.thread), te.index, generation: te.objectGeneration)
                    i += 1
                }
                _ = Self.s(w, .capClose, hc)
                if bad != 0 { break }
                rounds += 1
            }
            #expect(bad == 0 && rounds == 100)
        }

        /// The interleaving the race above may or may not reach, made by hand: domain_kill ends the domain after thread_create checked it
        /// and before the new thread is counted in. The thread is not admitted: it ends, and the reaped domain stays reaped and empty.
        @Test func aKillBetweenTheCheckAndTheCountEndsTheNewThread() throws {
            let w = IpcTests.world()
            #expect(Self.s(w, .domainCreate) == 0); let hc = Self.r1(w)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: hc), kind: .domain, need: Rights(bits: 0)) else { Issue.record("handle"); return }
            let rec = Arena.data(Kernel.arena(.domain), e.index)
            let t = Thread.create(domain: rec, sched: Thread.sched(w.server), entry: 0x10000, sp: 0x20000, arg: 0, core: 0)!   // the check passed: made
            Domain.kill(rec, code: 5)                                                                       // the kill: no thread counted, reaped at once
            #expect(Domain.state(rec) == 3)
            let r = Syscall.admit(Domain.capTable(w.dom), { Kernel.arena($0) }, t, into: rec)
            #expect(r.status == .revoked && Thread.state(t) == .exited && Domain.liveThreads(rec) == 0 && Domain.state(rec) == 3)
        }
    }
}
