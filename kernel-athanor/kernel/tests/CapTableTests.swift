// [BM] Arenas and capability tables on the development host (K.5), over real pages: 01 §1's lookup, the four cap_* calls,
// two generations (handle and object), D8's retirement, and the pin that holds an object's slot until the step ends.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct CapTableTests {
        static let arenaAt: UInt64 = 0x4010_0000, tableAt: UInt64 = 0x4020_0000
        static func arena(_ k: Kind) -> UInt64 { arenaAt }

        /// A fresh arena of `slots` objects and a table of `caps` capabilities.
        static func world(slots: UInt64 = 4, caps: UInt64 = 8) {
            Crucible.reset()
            _ = Arena.format(at: arenaAt, bytes: Arena.headerBytes + slots * Arena.slotBytes, kind: .doorbell)       // a kind whose part 2 does nothing: the objects here hold test numbers
            _ = CapTable.format(at: tableAt, bytes: CapTable.headerBytes + caps * CapTable.slotBytes)
        }
        static func newCap(rights: Rights = .grant, data: UInt64 = 7) -> (Handle, UInt64, UInt64) {
            let o = Arena.allocate(arenaAt, data: data)!
            let h = CapTable.install(tableAt, kind: .endpoint, index: o.index, objectGeneration: o.generation, rights: rights)!
            return (h, o.index, o.generation)
        }
        static func resolves(_ h: Handle, need: Rights = Rights(bits: 0), kind: Kind = .endpoint) -> Status {
            let (s, e) = CapTable.resolve(tableAt, h, kind: kind, need: need, arena: arena)
            if s == .ok, let e { Arena.unpin(arenaAt, e.index) }
            return s
        }

        @Test func aFreshHandleResolvesAndPinsItsObject() {
            Self.world()
            let (h, index, _) = Self.newCap(rights: Rights(bits: Rights.grant.bits | Rights.inspect.bits))
            #expect(h.raw != 0 && h.generation == 1)
            let (s, e) = CapTable.resolve(Self.tableAt, h, kind: .endpoint, need: .inspect, arena: Self.arena)
            #expect(s == .ok && e?.index == index && Arena.data(Self.arenaAt, index) == 7)
            Arena.unpin(Self.arenaAt, index)
            let (st, kind, rights) = CapTable.info(Self.tableAt, h)
            #expect(st == .ok && kind == .endpoint && rights.bits == Rights.grant.bits | Rights.inspect.bits)
        }

        @Test func eachWayAHandleCanBeWrong() {
            Self.world()
            let (h, _, _) = Self.newCap()
            #expect(Self.resolves(Handle.null) == .badHandle)
            #expect(Self.resolves(Handle(slot: 99, generation: 1)) == .badHandle)                      // past the table
            #expect(Self.resolves(Handle(slot: 5, generation: 1)) == .badHandle)                       // never issued
            #expect(Self.resolves(Handle(slot: h.slot, generation: h.generation + 1)) == .badHandle)   // a generation ahead
            #expect(Self.resolves(h, kind: .signal) == .badHandle)                                     // the wrong kind
            #expect(Self.resolves(h, need: .destroy) == .noRights)
            #expect(Self.resolves(h, need: .grant) == .ok)
        }

        @Test func aClosedSlotsOldHandleIsRevokedEvenWhenTheSlotIsReused() {
            Self.world()
            let (h, _, _) = Self.newCap()
            #expect(CapTable.close(Self.tableAt, h) == .ok)
            #expect(Self.resolves(h) == .revoked)
            #expect(CapTable.close(Self.tableAt, h) == .revoked)                                       // twice
            let (h2, _, _) = Self.newCap()
            #expect(h2.slot == h.slot && h2.generation == h.generation + 1)                            // the slot is reused, one generation on
            #expect(Self.resolves(h) == .revoked && Self.resolves(h2) == .ok)                          // the old handle never names the new occupant
        }

        @Test func destroyingTheObjectRevokesEveryHandleToIt() {
            Self.world(slots: 1)
            let (h, index, gen) = Self.newCap()
            let (st, copy) = CapTable.copy(Self.tableAt, h, rights: .grant, arena: Self.arena)
            #expect(st == .ok)
            Arena.destroy(Self.arenaAt, index, generation: gen)
            #expect(Self.resolves(h) == .revoked && Self.resolves(copy!) == .revoked)                  // O(1) each, no scan
            #expect(CapTable.close(Self.tableAt, h) == .ok)                                            // closing needs no live object
            #expect(Arena.isFree(Self.arenaAt, index))                                                 // nothing pinned: part 2 ran at once
            let again = Arena.allocate(Self.arenaAt, data: 9)!                                         // the slot's next occupant ...
            #expect(again.index == index && again.generation == gen + 1)
            let stale = CapTable.install(Self.tableAt, kind: .endpoint, index: index, objectGeneration: gen, rights: .grant)!
            #expect(Self.resolves(stale) == .revoked)                                                  // ... is not what the old generation names
        }

        @Test func aPinHoldsTheSlotUntilTheStepEnds() {
            Self.world()
            let (h, index, gen) = Self.newCap()
            #expect(Arena.pin(Self.arenaAt, index, generation: gen) == .pinned)
            Arena.destroy(Self.arenaAt, index, generation: gen)
            #expect(!Arena.isFree(Self.arenaAt, index))                                                // pinned: not reused yet
            #expect(Arena.pin(Self.arenaAt, index, generation: gen) == .gone)                          // and no new pin takes
            Arena.unpin(Self.arenaAt, index)
            #expect(Arena.isFree(Self.arenaAt, index))                                                 // the last unpin ran part 2
            #expect(Self.resolves(h) == .revoked)
        }

        @Test func rightsOnlyShrink() {
            Self.world()
            let (h, _, _) = Self.newCap(rights: Rights(bits: Rights.grant.bits | Rights.inspect.bits | Rights.destroy.bits))
            #expect(CapTable.attenuate(Self.tableAt, h, keep: Rights(bits: Rights.grant.bits | Rights.inspect.bits)) == .ok)
            #expect(Self.resolves(h, need: .destroy) == .noRights)                                     // gone, in place
            #expect(CapTable.attenuate(Self.tableAt, h, keep: .destroy) == .noRights)                  // cannot be got back
            #expect(CapTable.attenuate(Self.tableAt, h, keep: Rights(bits: 1 << 20)) == .invalid)       // a right no kind has
            let (c, copy) = CapTable.copy(Self.tableAt, h, rights: .inspect, arena: Self.arena)
            #expect(c == .ok && Self.resolves(copy!, need: .inspect) == .ok && Self.resolves(copy!, need: .grant) == .noRights)
            #expect(CapTable.copy(Self.tableAt, h, rights: .destroy, arena: Self.arena).0 == .noRights) // more than the source has
            #expect(CapTable.copy(Self.tableAt, copy!, rights: .inspect, arena: Self.arena).0 == .noRights)   // the copy has no GRANT
        }

        @Test func aFullTableAndAFullArenaSayNoMemory() {
            Self.world(slots: 2, caps: 2)
            let (h, _, _) = Self.newCap()
            #expect(CapTable.copy(Self.tableAt, h, rights: .grant, arena: Self.arena).0 == .ok)
            #expect(CapTable.copy(Self.tableAt, h, rights: .grant, arena: Self.arena).0 == .noMemory)   // two slots, both used
            #expect(Arena.allocate(Self.arenaAt, data: 1) != nil)
            #expect(Arena.allocate(Self.arenaAt, data: 1) == nil)                                      // two objects, both live
        }

        @Test func aSlotAtItsLastGenerationIsRetired() {
            Self.world()
            let (h, _, _) = Self.newCap()
            Crucible.writeWord(Self.tableAt + CapTable.headerBytes + h.slot * CapTable.slotBytes,
                               (Handle.maxGeneration - 1) | UInt64(Kind.endpoint.rawValue) << 40)   // one generation short of the end
            let last = Handle(slot: h.slot, generation: Handle.maxGeneration - 1)
            #expect(CapTable.close(Self.tableAt, last) == .ok)                                        // the generation reaches the maximum
            let (h2, _, _) = Self.newCap()
            #expect(h2.slot != h.slot)                                                                // the slot is never handed out again
            #expect(Self.resolves(last) == .revoked)
            #expect(h2.generation < Handle.maxGeneration)
        }

        @Test func anObjectAtItsLastGenerationIsRetired() {
            Self.world(slots: 1)
            // The pin library retires at its maximum, 2^47 - 1; put the slot one short of it by hand (a loop of 2^47 is not a test).
            let slot = Arena.slot(Self.arenaAt, 0)
            Crucible.writeWord(slot + UInt64(SlotWord.state), SoundPins.dead | ((SoundPins.generationMax - 1) << (SoundPins.pinBits + 1)))
            let o = Arena.allocate(Self.arenaAt, data: 3)!
            #expect(o.generation == SoundPins.generationMax - 1)
            Arena.destroy(Self.arenaAt, o.index, generation: o.generation)
            #expect(!Arena.isFree(Self.arenaAt, 0))                                                    // retired: never freed ...
            #expect(Arena.allocate(Self.arenaAt, data: 4) == nil)                                      // ... so never reused or wrapped
        }

        /// Two cores install and close capabilities in one table at once (IPC installs into a server's table from the client's core): every
        /// handle names what was put in it, the count comes back to zero, and the free list holds every slot once.
        @Test func twoCoresInstallAndCloseInOneTable() {
            Self.world(slots: 4, caps: 8)
            let a = Arena.allocate(Self.arenaAt, data: 1)!, b = Arena.allocate(Self.arenaAt, data: 2)!
            let errors: UInt64 = 0x3f00_1000
            Crucible.writeWord(errors, 0)
            Cores.two { k in
                let o = k == 0 ? a : b
                var n = 0
                while n < 20_000 {
                    if let h = CapTable.install(Self.tableAt, kind: .endpoint, index: o.index, objectGeneration: o.generation, rights: .grant) {
                        if case .entry(let e) = CapTable.find(Self.tableAt, h, kind: .endpoint, need: .grant), e.index == o.index {} else { Cores.count(errors) }
                        if CapTable.close(Self.tableAt, h) != .ok { Cores.count(errors) }
                    } else { Cores.count(errors) }
                    n += 1
                }
            }
            #expect(Crucible.readWord(errors) == 0 && CapTable.used(Self.tableAt) == 0)
            var seen = Set<UInt64>(), at = Crucible.readWord(Self.tableAt + 8), steps = 0              // the free list: slot + 1, through word 3 of each slot
            while at != 0, steps <= 8 { seen.insert(at - 1); steps += 1; at = Crucible.readWord(Self.tableAt + CapTable.headerBytes + (at - 1) * CapTable.slotBytes + 24) }
            #expect(seen.count == Int(CapTable.bumped(Self.tableAt)) && steps == seen.count && at == 0)
        }
    }
}
