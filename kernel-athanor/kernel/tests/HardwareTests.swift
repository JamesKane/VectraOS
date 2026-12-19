// [BM] lease and windows through registers, on the host: the root lease needs the HARDWARE authority, a window is never over memory, and
// a window maps as Device memory that no frame backs.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct HardwareTests {
        nonisolated(unsafe) static var arenas: [UInt64] = [UInt64](repeating: 0, count: 32)
        nonisolated(unsafe) static var table: UInt64 = 0, dom: UInt64 = 0, rec: UInt64 = 0
        static func arena(_ k: Kind) -> UInt64 { arenas[Int(k.rawValue)] }
        static func setup(authority: UInt64) -> UInt64 {
            FrameTableTests.handoff(FrameTableTests.machine(freeMiB: 32)); _ = FrameTable.boot()
            for k in [Kind.domain, .memory, .lease, .window, .line, .stream, .trap] {
                arenas[Int(k.rawValue)] = FrameTable.alloc()!
                _ = Arena.format(at: arenas[Int(k.rawValue)], bytes: 4096, kind: k)
            }
            table = FrameTable.alloc()!
            _ = Lines.boot()
            _ = CapTable.format(at: table, bytes: 4096)
            rec = Domain.create()!
            Domain.setAuthority(rec, authority)
            let o = Arena.allocate(arena(.domain), data: rec)!
            dom = CapTable.install(table, kind: .domain, index: o.index, objectGeneration: o.generation, rights: Rights(bits: Rights.manage.bits | Rights.grant.bits))!.raw
            return dom
        }
        static func call(_ c: Call, _ a: UInt64...) -> SyscallResult {
            let p = a + [UInt64](repeating: 0, count: 6 - a.count)
            return Syscall.dispatch(table: table, arena: arena, number: UInt64(c.rawValue), p[0], p[1], p[2], p[3], p[4], p[5], domain: rec)
        }

        @Test func theRootLeaseNeedsTheHardwareAuthority() {
            _ = Self.setup(authority: Domain.authorityLog)
            #expect(Self.call(.lease, 0).status == .noRights)
            _ = Self.setup(authority: Domain.authorityHardware)
            let r = Self.call(.lease, 0)
            #expect(r.status == .ok && r.r1 != 0)
            #expect(Self.call(.lease, 7).status == .invalid)
        }

        @Test func aWindowIsInsideTheLeaseAndNeverOverMemory() {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let device: UInt64 = 0x40_0000_0000
            #expect(Self.call(.lease, 1, lease, device, 4096).status == .ok)
            #expect(Self.call(.lease, 1, lease, device + 1, 4096).status == .invalid)                 // not page aligned
            #expect(Self.call(.lease, 1, lease, device, 0).status == .invalid)
            #expect(Self.call(.lease, 1, lease, Crucible.ramBase, 4096).status == .noRights)           // RAM
            #expect(Self.call(.lease, 1, lease, Crucible.ramBase + 0x20_0000, 1 << 20).status == .noRights)
            let narrow = Self.call(.capCopy, lease, UInt64(Rights.grant.bits)).r1                      // without MANAGE
            #expect(Self.call(.lease, 1, narrow, device, 4096).status == .noRights)
            #expect(Self.call(.lease, 1, Self.dom, device, 4096).status == .badHandle)                  // a Domain is not a lease
        }

        @Test func aWindowMapsAsDeviceMemoryWithNoFrameBehindIt() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let device: UInt64 = 0x40_0000_0000
            let window = Self.call(.lease, 1, lease, device, 3 * 4096).r1
            let free = FrameTable.freeFrames
            #expect(Self.call(.vmMap, d, window, 0, 4096, 0, 4).status == .noRights)                   // never executable
            #expect(Self.call(.vmMap, d, window, 2 * 4096, 2 * 4096, 0, 3).status == .invalid)         // past the window
            let map = Self.call(.vmMap, d, window, 4096, 2 * 4096, 0, 3)
            #expect(map.status == .ok)
            #expect(Domain.fault(Self.rec, map.r1 + 4096, want: .write))
            let t = try #require(Crucible.translate(Domain.root(Self.rec), map.r1 + 4096))
            #expect(t.pa == device + 2 * 4096)
            #expect(Self.call(.vmProtect, d, map.r1, 4096, 1).status == .ok)
            #expect(Self.call(.vmUnmap, d, map.r1, 2 * 4096).status == .ok && Domain.mappingCount(Self.rec) == 0)
            #expect(FrameTable.freeFrames + 4 >= free)                                                  // tables only: no object frames were held or freed
        }

        @Test func aLineIsAnInterruptThatBecomesAnEventAndIsHeldUntilAcknowledged() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let l = Self.call(.lease, 2, lease, 40, 1)
            #expect(l.status == .ok)
            #expect(Self.call(.lease, 2, lease, 40, 1).status == .busy)                          // one line to an interrupt
            #expect(Self.call(.lease, 2, lease, 5000, 0).status == .invalid)
            let slot = try #require(Lines.slot(forNumber: 40))
            guard case .entry(let entry) = CapTable.find(Self.table, Handle(raw: l.r1), kind: .line, need: Rights(bits: 0)) else { Issue.record("no line"); return }
            let rec = Arena.data(Self.arena(.line), entry.index)
            #expect(Signals.bits(rec) == 0)
            Lines.fire(slot: slot)
            #expect(Signals.bits(rec) == 1)
            let info = Self.call(.lease, 4, l.r1)
            #expect(info.status == .ok && info.r2 == 1 && info.r3 == 40)
            #expect(Self.call(.lease, 3, l.r1).status == .ok && Signals.bits(rec) == 0)
            Arena.destroy(Self.arena(.line), entry.index)                                         // the object ends (its domain ended)
            #expect(Lines.slot(forNumber: 40) == nil)                                           // the number is free again
            Lines.fire(slot: slot)                                                              // a late interrupt reaches nothing
            #expect(Self.call(.lease, 2, lease, 40, 0).status == .ok)
        }

        @Test func aStreamPinsPagesAndListsTheirDeviceAddresses() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let stream = Self.call(.lease, 5, lease, 0x18)
            #expect(stream.status == .ok)
            #expect(Self.call(.lease, 5, lease, 1 << 16).status == .invalid)
            let m = Self.call(.memCreate, 3, 1).r1
            let at = Self.call(.vmMap, d, m, 0, 3 * 4096, 0, 3).r1
            let out = at + 2 * 4096
            let attached = Self.call(.lease, 6, stream.r1, m, 0, 2 * 4096, out)
            #expect(attached.status == .ok && attached.r1 == 2)
            let rec = Self.rec
            _ = rec
            guard case .entry(let e) = CapTable.find(Self.table, Handle(raw: m), kind: .memory, need: Rights(bits: 0)) else { Issue.record("no memory"); return }
            let header = MemoryObject.header(Arena.data(Self.arena(.memory), e.index))
            #expect(CorePages.lookup(header, 0) != 0 && CorePages.lookup(header, 1) != 0)
            #expect(Self.call(.lease, 6, stream.r1, m, 0, 4 * 4096, out).status == .invalid)            // past the object
            #expect(Self.call(.lease, 6, stream.r1, m, 100, 4096, out).status == .invalid)             // not a page
            #expect(Self.call(.lease, 7, stream.r1, m, 0, 3 * 4096).status == .invalid)                // not what was attached
            #expect(Self.call(.lease, 7, stream.r1, m, 0, 2 * 4096).status == .ok)
            let ro = Self.call(.capCopy, m, UInt64(Rights.mapRead.bits)).r1
            #expect(Self.call(.lease, 6, stream.r1, ro, 0, 4096, out).status == .noRights)          // a device writes: it needs write
        }

        @Test func theEndOfALeaseQuiescesThenSeversWhatItMade() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            let device: UInt64 = 0x40_0000_0000
            let window = Self.call(.lease, 1, lease, device, 2 * 4096).r1
            let line = Self.call(.lease, 2, lease, 3, 0).r1
            let stream = Self.call(.lease, 5, lease, 0x18).r1
            let va = Self.call(.vmMap, d, window, 0, 4096, 0, 3)
            #expect(va.status == .ok)
            #expect(Domain.find(Self.rec, va.r1) != nil)
            #expect(Self.call(.lease, 11, lease).r1 == 0)
            #expect(Self.call(.lease, 9, lease, 0).status == .busy)                                    // quiescing: the holders are told by STATE
            #expect(Self.call(.lease, 11, lease).r1 == 1)
            #expect(Self.call(.lease, 1, lease, device + 0x10000, 4096).status == .revoked)           // nothing new derives
            #expect(Self.call(.lease, 4, line).status == .ok && Domain.find(Self.rec, va.r1) != nil)   // all still works while quiescing
            #expect(Self.call(.lease, 10, lease).status == .ok)                                         // DONE: severed
            #expect(Self.call(.lease, 11, lease).r1 == 2)
            #expect(Domain.find(Self.rec, va.r1) == nil)                                                // no mapping: a stray access is a page fault
            #expect(!Domain.fault(Self.rec, va.r1, want: Access(bits: 1)))
            #expect(Self.call(.vmMap, d, window, 0, 4096, 0, 3).status == .revoked)
            #expect(Self.call(.lease, 4, line).status == .revoked)
            #expect(Self.call(.lease, 6, stream, window, 0, 4096, 0).status == .revoked)
        }

        @Test func aSecondEndOrGoneSeversAtOnceAndDoneNeedsAnEnd() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let a = Self.call(.lease, 0).r1
            #expect(Self.call(.lease, 10, a).status == .invalid)                                        // DONE before END
            #expect(Self.call(.lease, 9, a, 0).status == .busy)
            #expect(Self.call(.lease, 9, a, 0).status == .ok && Self.call(.lease, 11, a).r1 == 2)       // the second END is the deadline
            let b = Self.call(.lease, 0).r1
            #expect(Self.call(.lease, 9, b, 1).status == .ok && Self.call(.lease, 11, b).r1 == 2)       // GONE skips quiescing
            #expect(Self.call(.lease, 9, b, 2).status == .invalid)
            let narrow = Self.call(.capCopy, b, UInt64(Rights.grant.bits)).r1
            #expect(Self.call(.lease, 9, narrow, 0).status == .noRights)
        }

        @Test func endingOneLeaseLeavesAnothersMappings() throws {
            let d = Self.setup(authority: Domain.authorityHardware)
            let one = Self.call(.lease, 0).r1, two = Self.call(.lease, 0).r1
            let w1 = Self.call(.lease, 1, one, 0x40_0000_0000, 4096).r1, w2 = Self.call(.lease, 1, two, 0x40_0001_0000, 4096).r1
            let m1 = Self.call(.vmMap, d, w1, 0, 4096, 0, 3).r1, m2 = Self.call(.vmMap, d, w2, 0, 4096, 0, 3).r1
            #expect(Self.call(.lease, 9, one, 1).status == .ok)
            #expect(Domain.find(Self.rec, m1) == nil && Domain.find(Self.rec, m2) != nil)
            #expect(Self.call(.vmMap, d, w2, 0, 4096, 0, 3).status == .ok)
        }

        @Test func aTrapIsAClosedSetOfFirmwareCallsFixedAtMintAndRevokedWithItsLease() throws {
            _ = Self.setup(authority: Domain.authorityHardware)
            let lease = Self.call(.lease, 0).r1
            #expect(Self.call(.lease, 12, lease, 0).status == .invalid)                                // no function
            #expect(Self.call(.lease, 12, lease, 8).status == .invalid)                                // a function the set has not
            let narrow = Self.call(.capCopy, lease, UInt64(Rights.grant.bits)).r1
            #expect(Self.call(.lease, 12, narrow, 1).status == .noRights)                              // minting needs MANAGE
            let probe = Self.call(.lease, 12, lease, 1)                                                // PROBE only
            #expect(probe.status == .ok)
            let seen = Crucible.firmwareCalls.count
            let version = Self.call(.lease, 13, probe.r1, 0)
            #expect(version.status == .ok && version.r1 == 0x1_0001 && Crucible.firmwareCalls.count == seen + 1)
            #expect(Self.call(.lease, 13, probe.r1, 1).status == .noRights)                            // reset is not in its mask
            #expect(Self.call(.lease, 13, probe.r1, 3).status == .invalid)
            #expect(Crucible.firmwareCalls.count == seen + 1)                                          // and the machine never saw it
            let noInvoke = Self.call(.capCopy, probe.r1, UInt64(Rights.grant.bits)).r1
            #expect(Self.call(.lease, 13, noInvoke, 0).status == .noRights)
            #expect(Self.call(.lease, 9, lease, 0).status == .busy)                                    // quiescing already stops it
            #expect(Self.call(.lease, 13, probe.r1, 0).status == .revoked)
            #expect(Self.call(.lease, 12, lease, 1).status == .revoked)
            #expect(Self.call(.lease, 10, lease).status == .ok)
            #expect(Self.call(.lease, 13, probe.r1, 0).status == .revoked)                             // the handle itself is gone after severing
        }
    }
}
