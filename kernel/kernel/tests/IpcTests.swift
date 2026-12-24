// [BM] Endpoint, badge and the four IPC calls on the host: a server thread on core 0 and a client on core 1 in one domain,
// buffers in a mapped data page.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct IpcTests {
        struct World { var dom: UInt64, server: UInt64, client: UInt64, fs: UInt64, fc: UInt64, base: UInt64, endpoint: UInt64, badge: UInt64 }

        static func world(badgeValue: UInt64 = 0xb0b) -> World {
            let (d, fs) = KernelTests.boot()
            let fc = FrameTable.alloc()!
            let m = MemoryObject.create(Kernel.arena(.memory), pages: 1, eager: false)!
            let h = MemoryObject.header(Arena.data(Kernel.arena(.memory), m.index))
            let (st, va) = Domain.map(d, header: h, objectPages: 1, offset: 0, pages: 1, hint: 0, access: Access(bits: 3), ceiling: Access(bits: 3), eager: false)
            #expect(st == .ok)
            let sv = KernelTests.makeOn0(d, arg: 1)
            let cl = Thread.create(domain: d, sched: Thread.sched(sv), entry: 0x10000, sp: 0, arg: 2, core: 1)!
            Scheduler.enqueue(cl, on: 1)
            #expect(Kernel.register(sv) && Kernel.register(cl))
            Crucible.hostCore = 0; #expect(Kernel.begin(core: 0, frame: fs) == .resume)
            Crucible.hostCore = 1; #expect(Kernel.begin(core: 1, frame: fc) == .resume)
            Crucible.hostCore = 0
            KernelTests.call(fs, .endpointCreate); #expect(Kernel.enter(core: 0, cause: .call, frame: fs) == .resume)
            let ep = Crucible.readWord(fs + 8)
            KernelTests.call(fs, .badgeMint, ep, badgeValue); #expect(Kernel.enter(core: 0, cause: .call, frame: fs) == .resume)
            return World(dom: d, server: sv, client: cl, fs: fs, fc: fc, base: va, endpoint: ep, badge: Crucible.readWord(fs + 8))
        }
        static func put(_ w: World, _ va: UInt64, _ words: [UInt64]) {
            for (i, v) in words.enumerated() { #expect(UserMemory.write(w.dom, va + UInt64(i) * 8, words: 1, from: scratch(v))) }
        }
        static func scratch(_ v: UInt64) -> UInt64 { let f = FrameTable.alloc()!; Crucible.writeWord(f, v); return f }
        static func get(_ w: World, _ va: UInt64, _ n: Int) -> [UInt64] {
            let f = FrameTable.alloc()!
            #expect(UserMemory.read(w.dom, va, words: UInt64(n), to: f))
            return (0..<n).map { Crucible.readWord(f + UInt64($0) * 8) }
        }
        static func client(_ w: World, _ n: Call, _ a: UInt64...) -> Resume {
            Crucible.hostCore = 1; KernelTests.call(w.fc, n, a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 0, a.count > 2 ? a[2] : 0, a.count > 3 ? a[3] : 0, a.count > 4 ? a[4] : 0, a.count > 5 ? a[5] : 0)
            return Kernel.enter(core: 1, cause: .call, frame: w.fc)
        }
        static func server(_ w: World, _ n: Call, _ a: UInt64...) -> Resume {
            Crucible.hostCore = 0; KernelTests.call(w.fs, n, a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 0, a.count > 2 ? a[2] : 0, a.count > 3 ? a[3] : 0, a.count > 4 ? a[4] : 0)
            Crucible.writeWord(w.fs + 5 * 8, a.count > 5 ? a[5] : 0)
            return Kernel.enter(core: 0, cause: .call, frame: w.fs)
        }

        @Test func aCallIsReceivedWithItsBadgeAndAnsweredByAReply() throws {
            let w = Self.world()
            let cbuf = w.base, sbuf = w.base + 0x400
            Self.put(w, cbuf, [11, 22, 33])
            #expect(Self.client(w, .ipcCall, w.badge, cbuf, 3, 0x7a6, 4) == .idle)                  // no server yet: the client sleeps (core 1 has nothing else)
            #expect(Thread.state(w.client) == .blocked)
            #expect(Self.server(w, .ipcRecv, w.endpoint, sbuf, 8) == .resume)
            #expect(Crucible.readWord(w.fs) == 0)                                                   // status ok
            let token = Crucible.readWord(w.fs + 8)
            #expect(Crucible.readWord(w.fs + 16) == 0x7a6 && Crucible.readWord(w.fs + 24) == 3 && Crucible.readWord(w.fs + 32) == 0xb0b)   // tag, words, badge
            #expect(Self.get(w, sbuf, 3) == [11, 22, 33])
            Self.put(w, sbuf + 0x100, [99, 98])
            Crucible.kicks = []
            #expect(Self.server(w, .ipcReply, token, sbuf + 0x100, 2, 0x5e5) == .resume && Crucible.readWord(w.fs) == 0)
            #expect(Thread.state(w.client) == .ready && Crucible.kicks == [1])
            #expect(Self.get(w, cbuf, 2) == [99, 98])                                               // the reply is in the caller\x27s buffer
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume)
            #expect(Crucible.readWord(w.fc) == 0 && Crucible.readWord(w.fc + 8) == 0x5e5 && Crucible.readWord(w.fc + 16) == 2)
            #expect(Self.server(w, .ipcReply, token, sbuf + 0x100, 2, 0) == .resume && Crucible.readWord(w.fs) == UInt64(Status.revoked.rawValue))   // a token is spent
        }

        @Test func aWaitingServerIsHandedTheCallAtOnce() throws {
            let w = Self.world()
            let cbuf = w.base, sbuf = w.base + 0x400
            Self.put(w, cbuf, [5, 6])
            #expect(Self.server(w, .ipcRecv, w.endpoint, sbuf, 8) == .idle && Thread.state(w.server) == .blocked)
            Crucible.kicks = []
            #expect(Self.client(w, .ipcCall, w.badge, cbuf, 2, 0x11, 1) == .idle)
            #expect(Thread.state(w.server) == .ready && Thread.state(w.client) == .blocked && Crucible.kicks == [0])
            Crucible.hostCore = 0
            #expect(Kernel.begin(core: 0, frame: w.fs) == .resume)
            #expect(Crucible.readWord(w.fs) == 0 && Crucible.readWord(w.fs + 16) == 0x11 && Crucible.readWord(w.fs + 24) == 2 && Crucible.readWord(w.fs + 32) == 0xb0b)
            #expect(Self.get(w, sbuf, 2) == [5, 6])
        }

        @Test func callsAreReceivedInOrderAndThePastTheLimitIsBusy() throws {
            let w = Self.world()
            Ipc.setLimit(Arena.data(Kernel.arena(.endpoint), Handle(raw: w.endpoint).slot), 2)
            Self.put(w, w.base, [1])
            var frames: [UInt64] = [w.fc], cores = [1]
            for c in [2, 3] {                                                                      // two more clients, on cores 2 and 3
                let t = Thread.create(domain: w.dom, sched: Thread.sched(w.server), entry: 0x10000, sp: 0, arg: UInt64(c), core: c)!
                #expect(Kernel.register(t)); Scheduler.enqueue(t, on: c)
                let f = FrameTable.alloc()!; Crucible.hostCore = c
                #expect(Kernel.begin(core: c, frame: f) == .resume); frames.append(f); cores.append(c)
            }
            for (i, tag) in [100, 200].enumerated() {
                Crucible.hostCore = cores[i]; KernelTests.call(frames[i], .ipcCall, w.badge, w.base, 1, UInt64(tag), 1)
                #expect(Kernel.enter(core: cores[i], cause: .call, frame: frames[i]) == .idle)      // queued
            }
            Crucible.hostCore = 3; KernelTests.call(frames[2], .ipcCall, w.badge, w.base, 1, 300, 1)
            #expect(Kernel.enter(core: 3, cause: .call, frame: frames[2]) == .resume)                // a third does not fit
            #expect(Crucible.readWord(frames[2]) == UInt64(Status.busy.rawValue))
            #expect(Self.server(w, .ipcRecv, w.endpoint, w.base + 0x400, 8) == .resume && Crucible.readWord(w.fs + 16) == 100)     // in order
            #expect(Self.server(w, .ipcRecv, w.endpoint, w.base + 0x400, 8) == .resume && Crucible.readWord(w.fs + 16) == 200)
        }

        /// Many callers queue at once, as many as there are threads; those that leave the queue, from its ends and its middle, are not served, and the
        /// others are, in order. When the endpoint ends, those still there fail.
        @Test func anyNumberOfThreadsQueues() throws {
            let w = Self.world(), base = Kernel.arena(.endpoint), index = Handle(raw: w.endpoint).slot, ep = Arena.data(base, index)
            var callers: [UInt64] = []
            for k in 0..<400 as Range<UInt64> {
                let t = k == 0 ? w.client : Thread.create(domain: w.dom, sched: Thread.sched(w.server), entry: 0x10000, sp: 0, arg: k, core: 1)!
                if k != 0 { #expect(Kernel.register(t)); Scheduler.enqueue(t, on: 1); Crucible.hostCore = 1; #expect(Kernel.begin(core: 1, frame: w.fc) == .resume) }
                callers.append(t)
                #expect(Self.client(w, .ipcCall, w.badge, w.base, 0, 1000 + k, 0) == .idle && Thread.state(t) == .blocked)
            }
            #expect(Ipc.queued(ep) == 400)
            let gone = [0, 1, 200, 398, 399]
            for g in gone { #expect(Ipc.cancel(ep, callers[g], receiving: false) && !Ipc.cancel(ep, callers[g], receiving: false)) }
            #expect(!Ipc.cancel(ep, callers[5], receiving: true) && Ipc.queued(ep) == 395)
            var tags: [UInt64] = []
            for _ in 0..<100 { #expect(Self.server(w, .ipcRecv, w.endpoint, w.base + 0x400, 8) == .resume); tags.append(Crucible.readWord(w.fs + 16)) }
            #expect(tags == Array(1002..<1102))
            #expect(Arena.destroy(base, index, generation: Arena.liveGeneration(base, index)!))
            #expect((102..<400).allSatisfy { gone.contains($0) || Thread.state(callers[$0]) == .ready && Crucible.readWord(Thread.registers(callers[$0])) == UInt64(Status.revoked.rawValue) })
        }

        @Test func aCapabilityTravelsWithTheCallAndTheReply() throws {
            let w = Self.world()
            let table = Domain.capTable(w.dom)
            let cbuf = w.base, sbuf = w.base + 0x400
            Self.put(w, cbuf, [7, w.badge])
            #expect(Self.client(w, .ipcCall, w.badge, cbuf, 2 | 1 << 8, 1, 4) == .idle)
            #expect(Self.server(w, .ipcRecv, w.endpoint, sbuf, 8) == .resume)
            #expect(Crucible.readWord(w.fs + 24) == 2 | 1 << 32)                                    // two words, one capability
            let got = Self.get(w, sbuf, 2)
            #expect(got[0] == 7 && got[1] != w.badge)                                               // the handle is the receiver's own
            guard case .entry(let e) = CapTable.find(table, Handle(raw: got[1]), kind: .badge, need: .call) else { Issue.record("no badge"); return }
            #expect(e.extra == 0xb0b)
            // and back: the server sends the same capability in its reply
            Self.put(w, sbuf + 0x100, [8, got[1]])
            #expect(Self.server(w, .ipcReply, Crucible.readWord(w.fs + 8), sbuf + 0x100, 2 | 1 << 8, 2) == .resume && Crucible.readWord(w.fs) == 0)
            #expect(Crucible.readWord(Thread.registers(w.client) + 16) == 2 | 1 << 32)
            #expect(Self.get(w, cbuf, 2)[1] != got[1])
        }

        @Test func theLastBadgeHandleClosingTellsTheServer() throws {
            let w = Self.world()
            let table = Domain.capTable(w.dom)
            let (cs, copy) = CapTable.copy(table, Handle(raw: w.badge), rights: Rights.call, arena: { Kernel.arena($0) })
            #expect(cs == .ok && copy != nil)
            let ep = Arena.data(Kernel.arena(.endpoint), Handle(raw: w.endpoint).slot)
            #expect(CapTable.close(table, Handle(raw: w.badge)) == .ok && Ipc.queued(ep) == 0)          // one handle is left
            #expect(CapTable.close(table, copy!) == .ok && Ipc.queued(ep) == 1)                         // the last: a notice is queued
            #expect(Self.server(w, .ipcRecv, w.endpoint, w.base + 0x400, 8) == .resume)
            #expect(Crucible.readWord(w.fs) == 0 && Crucible.readWord(w.fs + 8) == 0 && Crucible.readWord(w.fs + 16) == Ipc.badgeGoneTag)
            #expect(Crucible.readWord(w.fs + 24) == Ipc.kernelOrigin && Crucible.readWord(w.fs + 32) == 0xb0b)
            #expect(Ipc.queued(ep) == 0)
        }

        @Test func aReceiverWaitingForCallsIsWokenByTheNotice() throws {
            let w = Self.world()
            let table = Domain.capTable(w.dom)
            #expect(Self.server(w, .ipcRecv, w.endpoint, w.base + 0x400, 8) == .idle)                  // nothing to receive: it waits
            #expect(CapTable.close(table, Handle(raw: w.badge)) == .ok)
            #expect(Crucible.readWord(Thread.registers(w.server) + 16) == Ipc.badgeGoneTag && Crucible.readWord(Thread.registers(w.server) + 32) == 0xb0b)
        }

        @Test func aCapabilityWithoutGrantIsRefused() throws {
            let w = Self.world()
            let table = Domain.capTable(w.dom)
            _ = CapTable.attenuate(table, Handle(raw: w.badge), keep: Rights.call)
            Self.put(w, w.base, [7, w.badge])
            #expect(Self.client(w, .ipcCall, w.badge, w.base, 2 | 1 << 8, 1, 4) == .resume && Crucible.readWord(w.fc) == UInt64(Status.noRights.rawValue))
            Self.put(w, w.base, [7, 0x1234])
            #expect(Self.client(w, .ipcCall, w.endpoint, w.base, 2 | 1 << 8, 1, 4) == .resume && Crucible.readWord(w.fc) == UInt64(Status.badHandle.rawValue))
            #expect(Self.client(w, .ipcCall, w.endpoint, w.base, 1 | 3 << 8, 1, 4) == .resume && Crucible.readWord(w.fc) == UInt64(Status.invalid.rawValue))   // more caps than words
        }

        @Test func anEndedEndpointFailsItsQueuedCallers() throws {
            let w = Self.world()
            Self.put(w, w.base, [1])
            #expect(Self.client(w, .ipcCall, w.badge, w.base, 1, 1, 1) == .idle)
            #expect(Ipc.queued(Arena.data(Kernel.arena(.endpoint), Handle(raw: w.endpoint).slot)) == 1)
            let ep = Handle(raw: w.endpoint)
            Arena.destroy(Kernel.arena(.endpoint), ep.slot, generation: Arena.liveGeneration(Kernel.arena(.endpoint), ep.slot)!)                                          // the object ends: part 2 runs at once
            #expect(Thread.state(w.client) == .ready)
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == UInt64(Status.revoked.rawValue))
            #expect(Self.client(w, .ipcCall, w.badge, w.base, 1, 1, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.revoked.rawValue))   // and a later call
        }

        @Test func aBadBufferOrAHandleOfTheWrongKindIsRefused() throws {
            let w = Self.world()
            #expect(Self.client(w, .ipcCall, w.badge, 0x10, 1, 1, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.invalid.rawValue))   // unmapped
            #expect(Self.client(w, .ipcCall, w.badge, w.base, 40, 1, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.invalid.rawValue))  // over 32 words
            #expect(Self.client(w, .ipcRecv, w.badge, w.base, 8) == .resume && Crucible.readWord(w.fc) == UInt64(Status.noRights.rawValue))        // a badge cannot receive
            KernelTests.call(w.fs, .endpointCreate); _ = Kernel.enter(core: 0, cause: .call, frame: w.fs)
            #expect(Self.client(w, .ipcCall, 0, w.base, 1, 1, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.badHandle.rawValue))
        }
    }
}
