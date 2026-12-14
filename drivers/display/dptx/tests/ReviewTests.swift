// SPDX-License-Identifier: BSD-3-Clause

// Component review checks (docs/review.md): each fails while its finding stands.

import DPTX
import Testing

/// One rule spelled twice: `capacity` (which linlon offers modes by) has no
/// margin, `carries` (which `start` trains by) keeps 5 %. DMT's 2560x1600 at
/// 60 Hz on a sink whose best link is HBR x4 is offered and then refused,
/// after the engine's path has been torn down.
@Test func aModeWithinCapacityHasALinkThatCarriesIt() {
  let clock: UInt32 = 348_500
  #expect(clock <= LinkMath.capacity(maxRate: 0x0A, maxLanes: 4))  // linlon offers it
  #expect(!LinkMath.candidates(clock: clock, maxRate: 0x0A, maxLanes: 4).isEmpty)
}

/// A `start` any client of the link may call: a timing `isValid` passes must
/// not trap the transmitter's driver.
@Test func aValidTimingDoesNotTrapTheStreamRegisters() async {
  await #expect(processExitsWith: .success) {
    let t = StreamTiming(clock: 1000, hActive: 2_000_000_000, hSyncStart: 2_000_000_001, hSyncEnd: 2_000_000_002,
                         hTotal: 2_000_000_003, vActive: 1, vSyncStart: 2, vSyncEnd: 3, vTotal: 4, hPositive: true,
                         vPositive: true)
    if t.isValid { _ = LinkMath.streamRegisters(t, rate: 0x14, lanes: 4, invertSyncs: false) }
  }
}

/// A sink that never recovers its clock, recording the longest wait.
private struct SlowSink: TrainingCore {
  var longest = 0
  mutating func setPattern(_ pattern: UInt32, scrambled: Bool) {}
  mutating func wait(microseconds: Int) { longest = max(longest, microseconds) }
  mutating func transfer(_ r: AUXRequest) throws(AUXError) -> (AUXReply, [UInt8]) {
    (.ack, r.isRead ? [UInt8](repeating: 0, count: r.count) : [])
  }
}

/// DPCD 0x00E is the sink's byte: DisplayPort's longest interval is 16 ms
/// (values past 4 are reserved), and training runs under the sink's lock.
@Test func aTrainingStepWaitsNoLongerThanDisplayPortAllows() throws {
  var sink = SlowSink()
  var caps = [UInt8](repeating: 0, count: 16)
  caps[0xE] = 0x7F
  _ = try sink.train(rate: 0x14, lanes: 4, caps: caps, enhancedFraming: false, downspread: false)
  #expect(sink.longest <= 16_000, "a step waited \(sink.longest) us")
}
