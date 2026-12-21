// [BM] I/O ports (core/IoPorts.swift, lease op 18 PORTS): a lease grants a domain port ranges, the kernel's own ports are refused, a domain
// holds at most 16 ranges, severing the lease takes its ranges back everywhere, and a thread's switch loads its domain's ranges.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct IoPortsTests {
        typealias W = LeaseNoticeTests
        /// A child domain (its handle, its record) made by the test's domain.
        static func child(_ w: W.World) -> (handle: UInt64, rec: UInt64) {
            let h = W.call(w, .domainCreate, 0).r1
            guard case .entry(let e) = CapTable.find(w.table, Handle(raw: h), kind: .domain, need: Rights(bits: 0)) else { return (0, 0) }
            return (h, Arena.data(Kernel.arena(.domain), e.index))
        }

        @Test func aLeaseGrantsADomainARangeAndTheKernelsPortsAreRefused() {
            let w = W.world()
            let lease = W.call(w, .lease, 0).r1, (dom, rec) = Self.child(w)
            let changes = Crucible.portsChanges
            #expect(W.call(w, .lease, 18, lease, dom, 0x70, 2).status == .ok)                          // the CMOS clock's index and data
            #expect(IoPorts.frame(rec) != 0 && IoPorts.count(IoPorts.frame(rec)) == 1 && Crucible.portsChanges == changes + 1)
            let r = IoPorts.range(IoPorts.frame(rec), 0)
            #expect(r.base == 0x70 && r.count == 2)
            #expect(W.call(w, .lease, 18, lease, dom, 0x70, 2).status == .ok && IoPorts.count(IoPorts.frame(rec)) == 1)   // held already
            #expect(W.call(w, .lease, 18, lease, dom, 0x3f8, 8).status == .noRights)                   // the console
            #expect(W.call(w, .lease, 18, lease, dom, 0xcf8, 8).status == .noRights)                   // the reset register is inside
            #expect(W.call(w, .lease, 18, lease, dom, 0x70, 0).status == .invalid)
            #expect(W.call(w, .lease, 18, lease, dom, 0xffff, 2).status == .invalid)                   // past 65535
            #expect(W.call(w, .lease, 18, lease, lease, 0x70, 2).status == .badHandle)                 // a lease is not a domain
            let narrow = W.call(w, .capCopy, lease, UInt64(Rights.grant.bits | Rights.inspect.bits)).r1
            #expect(W.call(w, .lease, 18, narrow, dom, 0x60, 1).status == .noRights)                   // no MANAGE
        }

        @Test func aDomainHoldsSixteenRanges() {
            let w = W.world()
            let lease = W.call(w, .lease, 0).r1, (dom, rec) = Self.child(w)
            for k in 0..<IoPorts.maxRanges { #expect(W.call(w, .lease, 18, lease, dom, 0x100 + k * 4, 2).status == .ok) }
            #expect(W.call(w, .lease, 18, lease, dom, 0x200, 2).status == .limit && IoPorts.count(IoPorts.frame(rec)) == IoPorts.maxRanges)
        }

        @Test func severingTheLeaseTakesItsRangesBackAndAnotherLeasesStay() {
            let w = W.world()
            let root = W.call(w, .lease, 0).r1, child = W.call(w, .lease, 17, root, 0).r1, (dom, rec) = Self.child(w)
            #expect(W.call(w, .lease, 18, root, dom, 0x60, 1).status == .ok)
            #expect(W.call(w, .lease, 18, child, dom, 0x70, 2).status == .ok && IoPorts.count(IoPorts.frame(rec)) == 2)
            let changes = Crucible.portsChanges
            #expect(W.call(w, .lease, 9, child, 1).status == .ok)                                      // END with GONE: severed
            #expect(IoPorts.count(IoPorts.frame(rec)) == 1 && IoPorts.range(IoPorts.frame(rec), 0).base == 0x60 && Crucible.portsChanges == changes + 1)
            #expect(W.call(w, .lease, 18, child, dom, 0x70, 2).status == .revoked)                     // a lease past held grants nothing
        }

        @Test func aSwitchLoadsTheThreadsDomainsPorts() {
            let w = W.world()
            let lease = W.call(w, .lease, 0).r1, (dom, rec) = Self.child(w)
            #expect(W.call(w, .lease, 18, lease, dom, 0x70, 2).status == .ok)
            _ = KernelTests.makeOn0(rec, arg: 1)
            let f = FrameTable.alloc()!
            Crucible.hostCore = 0; Crucible.portsLoaded = 0
            #expect(Kernel.begin(core: 0, frame: f) == .resume && Crucible.portsLoaded == IoPorts.frame(rec) && Crucible.portsLoaded != 0)
        }
    }
}
