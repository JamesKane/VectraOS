// [BM] A lease's end, told (core/LeaseNotices.swift, lease op 19 NOTIFY): the holder's Signal gets one set of bits when the lease starts
// ending and another when it is severed, whichever way it ends, and at once for a lease already past held.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct LeaseNoticeTests {
        struct World { var table: UInt64, dom: UInt64 }
        static func world() -> World {
            let (d, _) = KernelTests.boot()
            Domain.setAuthority(d, Domain.authorityHardware)
            return World(table: Domain.capTable(d), dom: d)
        }
        static func call(_ w: World, _ c: Call, _ a: UInt64...) -> SyscallResult {
            let p = a + [UInt64](repeating: 0, count: 6 - a.count)
            return Syscall.dispatch(table: w.table, arena: { Kernel.arena($0) }, number: UInt64(c.rawValue), p[0], p[1], p[2], p[3], p[4], p[5], domain: w.dom)
        }
        /// The bits a Signal holds now.
        static func bits(_ w: World, _ signal: UInt64) -> UInt64 {
            guard case .entry(let e) = CapTable.find(w.table, Handle(raw: signal), kind: .signal, need: Rights(bits: 0)) else { return ~0 }
            return Signals.bits(Arena.data(Kernel.arena(.signal), e.index))
        }

        @Test func theHolderIsToldWhenTheLeaseQuiescesAndWhenItIsSevered() {
            let w = Self.world()
            let sig = Self.call(w, .signalCreate).r1, lease = Self.call(w, .lease, 0).r1
            #expect(Self.call(w, .lease, 19, lease, sig, 1 << 3, 1 << 7).status == .ok && Self.bits(w, sig) == 0)
            #expect(Self.call(w, .lease, 9, lease, 0).status == .busy && Self.bits(w, sig) == 1 << 3)        // END: quiescing
            #expect(Self.call(w, .lease, 10, lease).status == .ok && Self.bits(w, sig) == 1 << 3 | 1 << 7)    // DONE: clear
        }

        @Test func goneSkipsQuiescingAndAChildIsToldWithItsParent() {
            let w = Self.world()
            let sig = Self.call(w, .signalCreate).r1, root = Self.call(w, .lease, 0).r1
            let child = Self.call(w, .lease, 17, root, 0).r1
            #expect(Self.call(w, .lease, 19, child, sig, 1, 2).status == .ok)
            #expect(Self.call(w, .lease, 9, root, 1).status == .ok)                                           // END with GONE on the parent
            #expect(Self.bits(w, sig) == 2 && Self.call(w, .lease, 11, child).r1 == 2)                         // the child was severed: clear only
        }

        @Test func aLeaseAlreadyPastHeldIsToldAtOnce() {
            let w = Self.world()
            let sig = Self.call(w, .signalCreate).r1, lease = Self.call(w, .lease, 0).r1
            #expect(Self.call(w, .lease, 9, lease, 0).status == .busy)
            #expect(Self.call(w, .lease, 19, lease, sig, 4, 8).status == .ok && Self.bits(w, sig) == 4)
            #expect(Self.call(w, .lease, 19, lease, 0, 0, 0).status == .ok)                                    // unbound: DONE raises nothing
            #expect(Self.call(w, .lease, 10, lease).status == .ok && Self.bits(w, sig) == 4)
            #expect(Self.call(w, .lease, 19, lease, sig, 4, 8).status == .ok && Self.bits(w, sig) == 4 | 8)    // clear already
        }

        @Test func notifyChecksItsArguments() {
            let w = Self.world()
            let sig = Self.call(w, .signalCreate).r1, lease = Self.call(w, .lease, 0).r1
            #expect(Self.call(w, .lease, 19, lease, sig, 1 << 32, 0).status == .invalid)
            #expect(Self.call(w, .lease, 19, sig, sig, 1, 2).status == .badHandle)                             // a signal is not a lease
            #expect(Self.call(w, .lease, 19, lease, lease, 1, 2).status == .badHandle)                         // nor a lease a signal
            let mute = Self.call(w, .capCopy, sig, UInt64(Rights.grant.bits | Rights.waitFor.bits)).r1         // no RAISE
            #expect(Self.call(w, .lease, 19, lease, mute, 1, 2).status == .noRights)
            let blind = Self.call(w, .capCopy, lease, UInt64(Rights.grant.bits)).r1                            // no INSPECT
            #expect(Self.call(w, .lease, 19, blind, sig, 1, 2).status == .noRights)
        }
    }
}
