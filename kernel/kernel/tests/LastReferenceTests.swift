// [BM] Objects die at their last reference (design 01 section 5), not with the domain that made them: a Memory, Signal, Wait_Set, Doorbell or
// Endpoint another domain holds outlives its maker's reap and ends at that holder's last close; one nobody else holds ends with its maker. An
// Endpoint's references are its handles that can receive (REPLY). A Doorbell's end raises its gone bits on its Signal (02 section 5), which wakes
// a side asleep on it. On two cores: a last close racing the maker's reap ends the object once, and a sweep never ends one still held; a
// waiter going to sleep while the last doorbell handle closes takes the gone bits exactly once, woken or at once.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct LastReferenceTests {
        struct Dom { var rec: UInt64; var table: UInt64 }

        /// A domain with an arena slot (so what it makes is owned by it) and a counted table, and no threads: a kill reaps it at once.
        static func domain(counting: Bool = true) -> Dom {
            let rec = Domain.create()!
            let made = Arena.allocate(Kernel.arena(.domain), data: rec)!
            Domain.setIdentity(rec, index: made.index, parent: 0)
            CapTable.setCounting(Domain.capTable(rec), counting)
            return Dom(rec: rec, table: Domain.capTable(rec))
        }
        static func call(_ d: Dom, _ n: Call, _ a: UInt64...) -> SyscallResult {
            Syscall.dispatch(table: d.table, arena: { Kernel.arena($0) }, number: UInt64(n.rawValue), a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 0,
                             a.count > 2 ? a[2] : 0, a.count > 3 ? a[3] : 0, a.count > 4 ? a[4] : 0, a.count > 5 ? a[5] : 0, domain: d.rec)
        }
        /// A copy of `h` in `to`'s table, with `rights` (those of them it has).
        static func give(_ from: Dom, _ h: UInt64, _ rights: UInt32, to: Dom) -> UInt64 {
            let has = CapTable.info(from.table, Handle(raw: h)).2.bits
            let (s, n) = CapTable.copy(from.table, Handle(raw: h), rights: Rights(bits: rights & has), into: to.table, arena: { Kernel.arena($0) })
            #expect(s == .ok)
            return n?.raw ?? 0
        }
        static func live(_ kind: Kind) -> Int { HandleCountTests.live(kind) }
        static func resolves(_ d: Dom, _ h: UInt64, _ kind: Kind) -> Status {
            let (s, e) = CapTable.resolve(d.table, Handle(raw: h), kind: kind, need: Rights(bits: 0), arena: { Kernel.arena($0) })
            if let e { Arena.unpin(Kernel.arena(kind), e.index) }
            return s
        }
        static let all: UInt32 = 0xffff

        @Test func whatAnotherDomainHoldsOutlivesItsMakerAndEndsAtTheHoldersLastClose() throws {
            _ = KernelTests.boot()
            let a = Self.domain(), b = Self.domain()
            let before = (Self.live(.memory), Self.live(.signal), Self.live(.waitSet), Self.live(.doorbell))
            let m = Self.call(a, .memCreate, 2, 1).r1, s = Self.call(a, .signalCreate).r1, ws = Self.call(a, .waitsetCreate).r1
            let d = Self.call(a, .doorbell, 0, s, 1, 2).r1
            #expect(m != 0 && s != 0 && ws != 0 && d != 0)
            let bm = Self.give(a, m, Self.all, to: b), bs = Self.give(a, s, Self.all, to: b), bw = Self.give(a, ws, Self.all, to: b), bd = Self.give(a, d, Self.all, to: b)
            Domain.kill(a.rec, code: 9)                                                          // the maker ends: its handles close, its sweep runs
            #expect(Domain.state(a.rec) == 3)
            for (h, k) in [(bm, Kind.memory), (bs, .signal), (bw, .waitSet), (bd, .doorbell)] { #expect(Self.resolves(b, h, k) == .ok, "\(k)") }
            #expect(Self.call(b, .signalRaise, bs, 4).status == .ok && Self.call(b, .doorbell, 1, bd).status == .ok)
            #expect(Signals.bits(Arena.data(Kernel.arena(.signal), try #require(Self.index(b, bs, .signal)))) == 5)
            for h in [bm, bw, bd, bs] { #expect(CapTable.close(b.table, Handle(raw: h)) == .ok) }      // the holder's last closes end them
            #expect((Self.live(.memory), Self.live(.signal), Self.live(.waitSet), Self.live(.doorbell)) == before)
        }

        static func index(_ d: Dom, _ h: UInt64, _ kind: Kind) -> UInt64? {
            guard case .entry(let e) = CapTable.find(d.table, Handle(raw: h), kind: kind, need: Rights(bits: 0)) else { return nil }
            return e.index
        }

        @Test func whatNobodyElseHoldsEndsWithItsMaker() throws {
            _ = KernelTests.boot()
            let a = Self.domain()
            let before = (Self.live(.memory), Self.live(.signal), Self.live(.endpoint))
            #expect(Self.call(a, .memCreate, 1, 0).status == .ok && Self.call(a, .signalCreate).status == .ok && Self.call(a, .endpointCreate).status == .ok)
            #expect(Self.live(.signal) == before.1 + 1)
            Domain.kill(a.rec, code: 0)
            #expect((Self.live(.memory), Self.live(.signal), Self.live(.endpoint)) == before)
            // A table that does not count leaves everything its domain made to the domain, held elsewhere or not.
            let u = Self.domain(counting: false), b = Self.domain(counting: false)
            let s = Self.call(u, .signalCreate).r1
            let bs = Self.give(u, s, Self.all, to: b)
            Domain.kill(u.rec, code: 0)
            #expect(Self.resolves(b, bs, .signal) == .revoked && Self.live(.signal) == before.1)
            _ = CapTable.close(b.table, Handle(raw: bs))
        }

        @Test func anEndpointEndsAtItsLastHandleThatCanReceive() throws {
            _ = KernelTests.boot()
            let a = Self.domain(), b = Self.domain()
            let before = Self.live(.endpoint)
            // Only calling handles elsewhere: the maker's end ends it, and they are revoked.
            let e1 = Self.call(a, .endpointCreate).r1
            let badge = Self.call(a, .badgeMint, e1, 7).r1
            let caller = Self.give(a, e1, Rights.call.bits | Rights.grant.bits, to: b), bb = Self.give(a, badge, Rights.call.bits, to: b)
            // A receiving handle elsewhere: it lives on.
            let e2 = Self.call(a, .endpointCreate).r1
            let server = Self.give(a, e2, Rights.reply.bits | Rights.call.bits | Rights.grant.bits, to: b)
            #expect(Self.live(.endpoint) == before + 2)
            Domain.kill(a.rec, code: 0)
            #expect(Self.resolves(b, caller, .endpoint) == .revoked && Self.resolves(b, bb, .badge) == .revoked)
            #expect(Self.resolves(b, server, .endpoint) == .ok && Self.live(.endpoint) == before + 1)
            // A copy that can only call does not keep it; dropping REPLY in place gives the last reference back.
            let other = Self.give(b, server, Rights.call.bits, to: b)
            #expect(CapTable.attenuate(b.table, Handle(raw: server), keep: Rights.call) == .ok)
            #expect(Self.resolves(b, other, .endpoint) == .revoked && Self.live(.endpoint) == before)
            for h in [caller, bb, server, other] { _ = CapTable.close(b.table, Handle(raw: h)) }
        }

        @Test func aDoorbellRingsItsBitsOnlyAndItsLastHandleRaisesGone() throws {
            _ = KernelTests.boot()
            let a = Self.domain(), b = Self.domain()
            let before = Self.live(.doorbell)
            let s = Self.call(a, .signalCreate).r1
            let rec = Arena.data(Kernel.arena(.signal), try #require(Self.index(a, s, .signal)))
            #expect(Self.call(a, .doorbell, 0, s, 0, 2).status == .invalid)                 // nothing to ring
            #expect(Self.call(a, .doorbell, 0, s, 3, 2).status == .invalid)                 // the two sets overlap
            #expect(Self.call(a, .doorbell, 2, s).status == .invalid)                       // no such op
            let raiseOnly = Self.give(a, s, Rights.raise.bits | Rights.waitFor.bits, to: a)
            #expect(Self.call(a, .doorbell, 0, raiseOnly, 1, 2).status == .noRights)       // needs MANAGE on the signal
            let d = Self.call(a, .doorbell, 0, s, 1, 2)
            #expect(d.status == .ok)
            #expect(CapTable.info(a.table, Handle(raw: d.r1)).1 == .doorbell)
            #expect(Self.call(a, .doorbell, 1, d.r1).status == .ok && Signals.bits(rec) == 1)  // its ring bits, and only those
            let bd = Self.give(a, d.r1, Doorbells.ringRight.bits | Rights.grant.bits, to: b)
            let deaf = Self.give(b, bd, Rights.grant.bits, to: b)
            #expect(Self.call(b, .doorbell, 1, deaf).status == .noRights)                    // ringing needs RING
            Signals.clear(rec, ~0)
            #expect(CapTable.close(a.table, Handle(raw: d.r1)) == .ok && Signals.bits(rec) == 0)   // another handle holds it: no notice
            #expect(CapTable.close(b.table, Handle(raw: deaf)) == .ok && Signals.bits(rec) == 0)
            #expect(CapTable.close(b.table, Handle(raw: bd)) == .ok && Signals.bits(rec) == 2)     // the last one: gone
            #expect(Self.live(.doorbell) == before)
            // A holder's domain that ends is a last close too; and a doorbell whose signal has gone rings `Revoked` and tells nobody.
            Signals.clear(rec, ~0)
            let d2 = Self.call(a, .doorbell, 0, s, 4, 8).r1
            _ = Self.give(a, d2, Self.all, to: b); _ = CapTable.close(a.table, Handle(raw: d2))
            Domain.kill(b.rec, code: 0)
            #expect(Signals.bits(rec) == 8 && Self.live(.doorbell) == before)
            let d3 = Self.call(a, .doorbell, 0, s, 1, 2).r1
            _ = CapTable.close(a.table, Handle(raw: raiseOnly))
            #expect(CapTable.close(a.table, Handle(raw: s)) == .ok)                           // the signal's last handle: it ends
            #expect(Self.call(a, .doorbell, 1, d3).status == .revoked)
            #expect(CapTable.close(a.table, Handle(raw: d3)) == .ok)
            #expect(Self.live(.doorbell) == before)
        }

        /// The last handle's close in one domain and the maker's reap sweep on another core, through the handle count: the object ends once
        /// (one death, the slot free, its frame freed once), and a sweep that finds a handle still counted leaves the object alone.
        @Test func aLastCloseRacingTheMakersReapEndsTheObjectOnce() throws {
            _ = KernelTests.boot()
            Cores.touchFreeFrames()
            let base = Kernel.arena(.signal), owner: UInt64 = 0x77
            var rounds = 0, bad = 0
            while rounds < 500 {
                let free0 = FrameTable.freeFrames
                let rec = try #require(Signals.create())
                let made = try #require(Arena.allocate(base, data: rec, owner: owner))
                let held = rounds % 2 == 1                                                  // odd rounds: a second holder stays
                #expect(Arena.retain(base, made.index, generation: made.generation))
                if held { #expect(Arena.retain(base, made.index, generation: made.generation)) }
                Cores.two { k in
                    if k == 0 { Arena.release(base, made.index, generation: made.generation) }
                    else { var line = Domain.Line(); Domain.destroyIfOwned(.signal, base, made.index, by: owner, &line) }
                }
                if held {
                    if Arena.liveGeneration(base, made.index) != made.generation || Arena.handles(base, made.index) != 1 { bad += 1; break }
                    Arena.release(base, made.index, generation: made.generation)
                }
                let st = Crucible.readWord(Arena.slot(base, made.index) + UInt64(SlotWord.state))
                if st != SoundPins.dead | (made.generation + 1) << (SoundPins.pinBits + 1) || !Arena.isFree(base, made.index)
                    || FrameTable.freeFrames != free0 { bad += 1; break }
                rounds += 1
            }
            #expect(bad == 0 && rounds == 500)
        }

        /// A side goes to sleep on its signal on one core while its peer's last doorbell handle closes on another: it takes the gone bits
        /// exactly once, at once if the notice came first, or woken by it.
        @Test func aWaiterIsWokenByItsPeersDeath() throws {
            _ = KernelTests.boot()
            let a = Self.domain(), b = Self.domain()
            let t = SchedulerTests.thread(a.rec)
            Scheduler.enqueue(t, on: 0)
            var core = 0
            #expect(Scheduler.pickNext(0) == t)                                           // it runs on core 0
            Cores.touchFreeFrames()
            let outcome = FrameTable.alloc()!                                              // 1: took the bits at once, 2: slept, 3: wrong
            let spinWord = Cores.meet + 64
            var rounds = 0, bad = 0
            while rounds < 300 {
                let s = Self.call(a, .signalCreate).r1
                guard case .entry(let se) = CapTable.find(a.table, Handle(raw: s), kind: .signal, need: Rights(bits: 0)) else { bad += 1; break }
                let rec = Arena.data(Kernel.arena(.signal), se.index)
                let d = Self.call(a, .doorbell, 0, s, 1, 2).r1
                let bd = Self.give(a, d, Self.all, to: b)
                _ = CapTable.close(a.table, Handle(raw: d))                                // the peer holds the only one
                Crucible.writeWord(outcome, 0)
                Crucible.writeWord(Thread.registers(t), 0x99); Crucible.writeWord(Thread.registers(t) + 8, 0)
                let waitCore = core
                Cores.two { k in
                    if k == 0 { _ = CapTable.close(b.table, Handle(raw: bd)); return }        // the peer's last handle: gone
                    var spin = 0
                    while spin < rounds % 50 * 6 { Cores.count(spinWord); spin += 1 }      // a different head start each round, so both orders come
                    switch Signals.wait(rec, index: se.index, generation: se.objectGeneration, mask: 2, deadline: 0, me: t, core: waitCore) {
                    case .result(let st, let r1, _, _, _): Crucible.writeWord(outcome, st == .ok && r1 == 2 ? 1 : 3)
                    case .blocked: Crucible.writeWord(outcome, 2)
                    }
                }
                switch Crucible.readWord(outcome) {
                case 1: break
                case 2:                                                                    // woken: queued somewhere, with the bits in its registers
                    core = Int(Thread.lastCore(t))
                    if Thread.state(t) != .ready || Crucible.readWord(Thread.registers(t)) != 0 || Crucible.readWord(Thread.registers(t) + 8) != 2
                        || Scheduler.pickNext(core) != t { bad += 1 }
                default: bad += 1
                }
                if bad != 0 || Signals.bits(rec) != 0 || Self.live(.doorbell) != 0 {      // taken once; the doorbell is gone
                    Issue.record("round \(rounds): outcome \(Crucible.readWord(outcome)) bits \(Signals.bits(rec)) doorbells \(Self.live(.doorbell)) state \(Thread.state(t))")
                    bad += 1; break
                }
                _ = CapTable.close(a.table, Handle(raw: s))
                rounds += 1
            }
            #expect(bad == 0 && rounds == 300)
        }
    }
}
