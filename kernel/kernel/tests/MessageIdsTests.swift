// [BM] The ITS DeviceID of a PCI requester id, read from the IORT mappings the loader leaves (handoff words 46 and 47), built by hand.
import Testing
@testable import AthanorCore

extension Core {
@Suite struct MessageIdsTests {
    static let table = Crucible.ramBase + 0x7f000

    /// (segment, input base, last, output base, single, reaches)
    static func build(_ entries: [(UInt64, UInt64, UInt64, UInt64, Bool, Bool)], count: UInt64? = nil) {
        Crucible.reset()
        Crucible.write(Handoff.base, Handoff.magic)
        Crucible.write(Handoff.base + 46 * 8, entries.isEmpty ? 0 : table)
        Crucible.write(Handoff.base + 47 * 8, count ?? UInt64(entries.count))
        for (i, e) in entries.enumerated() {
            let at = table + UInt64(i) * 32
            Crucible.write(at, e.0 | (e.4 ? 1 << 32 : 0) | (e.5 ? 1 << 33 : 0))
            Crucible.write(at + 8, e.1 | e.2 << 32)
            Crucible.write(at + 16, e.3 | 7 << 32)
            Crucible.write(at + 24, 0)
        }
    }

    @Test func aRunMapsWithItsOffset() {
        Self.build([(0, 0x100, 0xff, 0x8000, false, true), (1, 0, 0xffff, 0x2_0000, false, true)])
        #expect(MessageIds.fromIort && MessageIds.entries == 2)
        #expect(MessageIds.deviceId(0x100) == 0x8000)
        #expect(MessageIds.deviceId(0x1ff) == 0x80ff)
        #expect(MessageIds.deviceId(1 << 16 | 0x18) == 0x2_0018)                          // segment 1's own run
    }

    @Test func anIdOutsideEveryRangeHasNone() {
        Self.build([(0, 0x100, 0xff, 0x8000, false, true)])
        #expect(MessageIds.deviceId(0xff) == nil)
        #expect(MessageIds.deviceId(0x200) == nil)
        #expect(MessageIds.deviceId(2 << 16 | 0x100) == nil)                              // no run for segment 2
    }

    @Test func aRunToAnotherItsHasNone() {
        Self.build([(0, 0, 0xffff, 0, false, false), (0, 0, 0xffff, 0x40, false, true)])
        #expect(MessageIds.deviceId(0x18) == nil)                                         // the first run that covers it wins
    }

    @Test func aSingleMappingCoversWhatNoRunDoes() {
        Self.build([(0, 0, 0, 0x42, true, true), (0, 0x10, 0xf, 0x500, false, true)])
        #expect(MessageIds.deviceId(0x18) == 0x508)
        #expect(MessageIds.deviceId(0x30) == 0x42)
        Self.build([(0, 0, 0, 0x42, true, false)])
        #expect(MessageIds.deviceId(0x30) == nil)
    }

    @Test func withoutAnIortTheRequesterIdIsTheDeviceId() {
        Self.build([])
        #expect(!MessageIds.fromIort)
        #expect(MessageIds.deviceId(0x18) == 0x18)
        Crucible.reset()                                                                  // no handoff at all
        #expect(MessageIds.deviceId(0x18) == 0x18)
    }

    @Test func aCountPastTheTableIsBounded() {
        Self.build([(0, 0x100, 0xff, 0x8000, false, true)], count: 1 << 40)
        #expect(MessageIds.entries == MessageIds.maxEntries)
        #expect(MessageIds.deviceId(0x100) == 0x8000)
        #expect(MessageIds.deviceId(0x18) == nil)
    }
}
}
