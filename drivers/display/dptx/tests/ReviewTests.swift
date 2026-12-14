// SPDX-License-Identifier: BSD-3-Clause

// Component review checks (docs/review.md): each fails while its finding stands.

import DPTX
import Testing

/// One rule: a clock is within `capacity` (which linlon offers modes by) where
/// a link carries it (which `start` trains by), for any sink.
@Test(arguments: [UInt8(0x06), 0x0A, 0x14], [0, 1, 2, 3, 4, 5])
func capacityIsTheFastestClockALinkCarries(rate: UInt8, lanes: Int) {
  let clock = LinkMath.capacity(maxRate: rate, maxLanes: lanes)
  if lanes > 0 { #expect(!LinkMath.candidates(clock: clock, maxRate: rate, maxLanes: lanes).isEmpty) }
  #expect(LinkMath.candidates(clock: clock + 1, maxRate: rate, maxLanes: lanes).isEmpty)
}

/// DMT's 2560x1600 at 60 Hz isn't offered on a sink whose best link is HBR x4.
@Test func aModeNoLinkCarriesIsNotWithinCapacity() {
  #expect(LinkMath.capacity(maxRate: 0x0A, maxLanes: 4) < 348_500)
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

/// Firmware's stream is scaled only between two links that are ones.
@Test func aLinkWithNoRateScalesNothing() {
  #expect(LinkMath.rescaled(transferUnit: 64, window: 1000, from: (0, 4), to: (0x0A, 4)) == nil)
  #expect(LinkMath.rescaled(transferUnit: 64, window: 1000, from: (0x0A, 4), to: (0x0A, 0)) == nil)
  let halved = LinkMath.rescaled(transferUnit: 64 | 32 << 16, window: 1000, from: (0x0A, 4), to: (0x14, 4))
  #expect(halved?.transferUnit == 64 | 16 << 16 && halved?.window == 2000)
}

/// A sink whose EDID read fails: 0x00-0x0F and 0x200 answer, I2C does not.
private struct NoEDID: AUXChannel {
  var dead = false
  mutating func transfer(_ r: AUXRequest) throws(AUXError) -> (AUXReply, [UInt8]) {
    if dead { throw .timedOut }
    if r.isI2C { return (.nack, []) }
    var out = [UInt8](repeating: 0, count: r.count)
    if r.address == 0x200 { out[0] = 1 }
    if r.address == 0 { out[1] = 0x14; out[2] = 4 }
    return (.ack, out)
  }
}

/// Each read's values are its own: what failed is empty, not the last sink's.
@Test func aFailedReadKeepsNothingOfTheLastSink() {
  var sink = NoEDID()
  let r = SinkReading.read(&sink, retry: {})
  #expect(r.capabilities?.maxRate == 0x14 && r.count == 1 && r.edid.isEmpty && r.failure == .nack)
  sink.dead = true
  var waits = 0
  let gone = SinkReading.read(&sink, retry: { waits += 1 })
  #expect(gone.capabilities == nil && gone.count == 0 && gone.edid.isEmpty && gone.failure == .timedOut && waits == 4)
}
