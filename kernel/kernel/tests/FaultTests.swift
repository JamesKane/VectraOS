// [BM] fault_bind and the fault call on the host (slice 8c): a child domain's unfillable fault becomes a call on the endpoint bound to it,
// a server answers with a verdict, and a fault with nowhere to go ends the domain. Sequenced by calls, never by time.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct FaultTests {
        typealias W = IpcTests.World
        static let pc: UInt64 = 0x10040, sp: UInt64 = 0x1f000

        /// A child bound to the world's badge, faulting at `address`: blocked in its fault call. The registers it faulted with are set.
        static func faulted(_ w: W, address: UInt64 = 0xdead_0000) -> KillTests.Child {
            let k = KillTests.child(w)
            #expect(KillTests.s(w, .faultBind, k.handle, w.badge) == 0)
            Crucible.writeWord(k.frame + 32 * 8, pc); Crucible.writeWord(k.frame + 31 * 8, sp); Crucible.writeWord(k.frame, 0x5555)
            Crucible.hostCore = k.core
            #expect(Kernel.enter(core: k.core, cause: .fault(address: address, write: true, translation: true, syndrome: 0x9600_0045), frame: k.frame) == .idle)
            #expect(Thread.state(k.thread) == .blocked)
            return k
        }
        /// The server takes the fault call: its token, and the 8 words.
        static func take(_ w: W) -> (token: UInt64, words: [UInt64], r3: UInt64, badge: UInt64) {
            #expect(KillTests.s(w, .ipcRecv, w.endpoint, w.base + 0x400, 8) == 0)
            let token = KillTests.r1(w), r3 = Crucible.readWord(w.fs + 24), badge = Crucible.readWord(w.fs + 32)
            #expect(UserMemory.read(w.dom, w.base + 0x400, words: 8, to: Thread.messageAddress(w.server)))
            var words: [UInt64] = []
            for i in 0..<8 as Range<UInt64> { words.append(Crucible.readWord(Thread.messageAddress(w.server) + i * 8)) }
            return (token, words, r3, badge)
        }
        static func reply(_ w: W, _ token: UInt64, tag: UInt64, _ values: UInt64...) -> UInt64 {
            for (i, v) in values.enumerated() { Crucible.writeWord(Thread.messageAddress(w.server) + UInt64(i) * 8, v) }
            #expect(UserMemory.write(w.dom, w.base + 0x800, words: UInt64(values.count), from: Thread.messageAddress(w.server)))
            return KillTests.s(w, .ipcReply, token, w.base + 0x800, UInt64(values.count), tag)
        }

        @Test func aFaultArrivesAsACallWithItsRecord() throws {
            let w = IpcTests.world()
            let k = Self.faulted(w)
            let t = Self.take(w)
            #expect(t.r3 == 8 | Ipc.kernelOrigin && t.badge == 0xb0b)
            #expect(t.words[1] == 1 && t.words[2] == 0xdead_0000 && t.words[3] == Self.pc && t.words[4] == Self.sp)
            #expect(t.words[5] == 0x9600_0045 && t.words[7] == 1)
            #expect(t.words[0] == Thread.selfIndex(k.thread) | Thread.selfGeneration(k.thread) << 24)
        }

        /// The domains a shortage was told of (the kernel is told by a function, which captures nothing).
        nonisolated(unsafe) static var told: [UInt64] = []

        /// With no frame free, a touch the mapping allows is a fault of its own kind, and the shortage is told of once: not again for the next fault or
        /// a call refused, but when it comes back after a time without.
        @Test func aTouchWithNoFrameFreeSaysSoAndIsToldOnce() throws {
            let (w, _, k, va, _) = PagerTests.world(flags: 4, pages: 4, max: 4)
            #expect(KillTests.s(w, .faultBind, k.handle, w.badge) == 0)
            #expect(Domain.fault(w.dom, w.base, want: .write))                                          // the server's buffer has its page
            var held: [UInt64] = []
            unsafe Self.told = []
            unsafe Kernel.shortageBegins = { unsafe FaultTests.told.append($0) }
            defer { unsafe Kernel.shortageBegins = nil }
            while let f = FrameTable.alloc() { held.append(f) }
            #expect(unsafe Self.told.isEmpty)
            #expect(PagerTests.touch(k, va, write: true) == .idle)
            var t = Self.take(w)
            #expect(t.words[1] == 7 && t.words[2] == va && t.words[7] == 1 && (unsafe Self.told) == [k.rec])
            #expect(Self.reply(w, t.token, tag: 0) == 0)                                                // resumed, and it touches again
            Crucible.hostCore = k.core
            #expect(Kernel.begin(core: k.core, frame: k.frame) == .resume && PagerTests.touch(k, va, write: true) == .idle)
            #expect(KillTests.s(w, .memCreate, 1, 1) == UInt64(Status.noMemory.rawValue) && (unsafe Self.told.count) == 1)
            t = Self.take(w)
            #expect(t.words[1] == 7)
            unsafe Crucible.clock += FrameTable.spell
            #expect(KillTests.s(w, .memCreate, 1, 1) == UInt64(Status.noMemory.rawValue) && (unsafe Self.told) == [k.rec, w.dom])
            FrameTable.free(held.removeLast()); for f in held { FrameTable.free(f) }
            #expect(Self.reply(w, t.token, tag: 0) == 0)
            Crucible.hostCore = k.core
            #expect(Kernel.begin(core: k.core, frame: k.frame) == .resume && PagerTests.touch(k, va, write: true) == .resume)
        }

        @Test func resumeLeavesTheRegistersAloneAndResumeAtChangesThreeOfThem() throws {
            let w = IpcTests.world()
            var k = Self.faulted(w)
            var t = Self.take(w)
            #expect(Self.reply(w, t.token, tag: 0) == 0)
            #expect(Thread.state(k.thread) == .ready)
            let r = Thread.registers(k.thread)
            #expect(Crucible.readWord(r + 32 * 8) == Self.pc && Crucible.readWord(r + 31 * 8) == Self.sp && Crucible.readWord(r) == 0x5555)
            k = KillTests.child(w)                                                                  // a second child, resumed elsewhere
            #expect(KillTests.s(w, .faultBind, k.handle, w.badge) == 0)
            Crucible.writeWord(k.frame + 32 * 8, Self.pc); Crucible.writeWord(k.frame + 31 * 8, Self.sp); Crucible.writeWord(k.frame, 0x5555); Crucible.writeWord(k.frame + 8, 0x6666)
            Crucible.hostCore = k.core
            #expect(Kernel.enter(core: k.core, cause: .fault(address: 0x1000, write: false, translation: false, syndrome: 0x9600_004f), frame: k.frame) == .idle)
            t = Self.take(w)
            #expect(t.words[1] == 2 && t.words[7] == 0)                                                 // a permission fault, a read
            #expect(Self.reply(w, t.token, tag: 1, 0x10100, 0x1e000, 77) == 0)
            let r2 = Thread.registers(k.thread)
            #expect(Crucible.readWord(r2 + 32 * 8) == 0x10100 && Crucible.readWord(r2 + 31 * 8) == 0x1e000 && Crucible.readWord(r2) == 77 && Crucible.readWord(r2 + 8) == 0x6666)
        }

        @Test func killThreadAndKillDomainEndWhatTheyName() throws {
            let w = IpcTests.world()
            var k = Self.faulted(w)
            var t = Self.take(w)
            #expect(Self.reply(w, t.token, tag: 2) == 0)
            Crucible.hostCore = k.core
            #expect(Kernel.begin(core: k.core, frame: k.frame) == .idle)                               // the killed thread is discarded
            #expect(KillTests.info(w, k) == (0, 0, 0))                                                 // the thread ended; its domain lives on, empty
            k = Self.faulted(w, address: 0x2000)
            t = Self.take(w)
            #expect(Self.reply(w, t.token, tag: 3, 77) == 0)
            Crucible.hostCore = k.core
            #expect(Kernel.begin(core: k.core, frame: k.frame) == .idle)
            #expect(KillTests.info(w, k) == (2, 77, 0))
        }

        @Test func anUnknownVerdictOrACapabilityIsInvalidAndKeepsTheToken() throws {
            let w = IpcTests.world()
            let k = Self.faulted(w)
            let t = Self.take(w)
            #expect(Self.reply(w, t.token, tag: 9) == UInt64(Status.invalid.rawValue))
            #expect(Self.reply(w, t.token, tag: 1) == UInt64(Status.invalid.rawValue))                // ResumeAt needs a pc
            #expect(KillTests.s(w, .ipcReply, t.token, w.base, 1 | 1 << 8, 0) == UInt64(Status.invalid.rawValue))   // capabilities in a verdict
            #expect(Thread.state(k.thread) == .blocked)
            #expect(Self.reply(w, t.token, tag: 0) == 0 && Thread.state(k.thread) == .ready)
        }

        @Test func aFaultWithNowhereToGoEndsTheDomain() throws {
            let w = IpcTests.world()
            let k = KillTests.child(w)                                                              // nothing bound
            Crucible.hostCore = k.core
            #expect(Kernel.enter(core: k.core, cause: .fault(address: 0xdead_0000, write: false), frame: k.frame) == .idle)
            #expect(KillTests.info(w, k) == (2, Kernel.faultExit | 0xdead_0000, 0))
            let k2 = KillTests.child(w)                                                             // bound, then unbound
            #expect(KillTests.s(w, .faultBind, k2.handle, w.badge) == 0 && KillTests.s(w, .faultBind, k2.handle, 0) == 0)
            Crucible.hostCore = k2.core
            #expect(Kernel.enter(core: k2.core, cause: .fault(address: 0x3000, write: false), frame: k2.frame) == .idle)
            #expect(KillTests.info(w, k2).state == 2)
        }

        /// An SError from EL0 (the arm64 entry gives it as a fault with no address, not a translation, ESR's EC 0x2F): it reaches the fault
        /// endpoint as any unfillable fault does, its syndrome intact, and with nothing bound it ends the domain, not the kernel.
        @Test func anSErrorIsAFaultOfTheThreadThatRan() throws {
            let w = IpcTests.world()
            let k = KillTests.child(w)
            #expect(KillTests.s(w, .faultBind, k.handle, w.badge) == 0)
            Crucible.hostCore = k.core
            #expect(Kernel.enter(core: k.core, cause: .fault(address: 0, write: false, translation: false, syndrome: 0xbe00_0000), frame: k.frame) == .idle)
            let t = Self.take(w)
            #expect(t.words[1] == 2 && t.words[2] == 0 && t.words[5] >> 26 == 0x2f && t.words[7] == 0)
            #expect(Self.reply(w, t.token, tag: 2) == 0)                                                // the verdict: end the thread
            let k2 = KillTests.child(w)                                                             // nothing bound
            Crucible.hostCore = k2.core
            #expect(Kernel.enter(core: k2.core, cause: .fault(address: 0, write: false, translation: false, syndrome: 0xbe00_0000), frame: k2.frame) == .idle)
            #expect(KillTests.info(w, k2) == (2, Kernel.faultExit, 0))
        }
        @Test func aFaultBypassesTheQueueLimit() throws {
            let w = IpcTests.world()
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: w.endpoint), kind: nil, need: Rights(bits: 0)) else { Issue.record("endpoint"); return }
            let ep = Arena.data(Kernel.arena(.endpoint), e.index)
            Ipc.setLimit(ep, 0)
            let k = Self.faulted(w)
            #expect(Ipc.queued(ep) == 1 && Thread.state(k.thread) == .blocked)
        }

        @Test func aFaultingDomainKilledWhileItsCallIsTakenRevokesTheToken() throws {
            let w = IpcTests.world()
            let k = Self.faulted(w)
            let t = Self.take(w)
            #expect(KillTests.s(w, .domainKill, k.handle, 5) == 0)
            Crucible.hostCore = k.core
            _ = Kernel.begin(core: k.core, frame: k.frame)
            #expect(KillTests.info(w, k).state == 2)
            #expect(Self.reply(w, t.token, tag: 0) == UInt64(Status.revoked.rawValue))
        }

        @Test func faultBindNeedsManageAndAnEndpointToCall() throws {
            let w = IpcTests.world()
            let k = KillTests.child(w)
            #expect(KillTests.s(w, .faultBind, k.handle, 0x7777) == UInt64(Status.badHandle.rawValue))
            #expect(KillTests.s(w, .capAttenuate, k.handle, UInt64(Rights.inspect.bits)) == 0)
            #expect(KillTests.s(w, .faultBind, k.handle, w.badge) == UInt64(Status.noRights.rawValue))
        }

        @Test func aServerThatEndsTakesItsFaultersDomainsWithIt() throws {
            let w = IpcTests.world()
            let k = Self.faulted(w)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: w.endpoint), kind: nil, need: Rights(bits: 0)) else { Issue.record("endpoint"); return }
            Ipc.close(Arena.data(Kernel.arena(.endpoint), e.index))                                  // the endpoint ends: its queued fault fails
            Crucible.hostCore = k.core
            _ = Kernel.begin(core: k.core, frame: k.frame)
            #expect(KillTests.info(w, k).state == 2)
        }
    }
}
