// SPDX-License-Identifier: BSD-3-Clause

// Component review checks (docs/review.md): each fails while its finding stands.

import DPTX
import Testing

/// linlon offers a mode up to the link's `capacity`; `start` must then have a
/// link that carries it.
@Test(arguments: [UInt8(0x06), 0x0A, 0x14], [1, 2, 4])
func aClockWithinCapacityHasALinkThatCarriesIt(rate: UInt8, lanes: Int) {
  let clock = LinkMath.capacity(maxRate: rate, maxLanes: lanes)
  #expect(!LinkMath.candidates(clock: clock, maxRate: rate, maxLanes: lanes).isEmpty,
          "capacity \(clock) kHz is offered and refused")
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

/// A sink that asks for another drive level every time and never recovers,
/// counting the time training waits.
private struct SlowSink: TrainingCore {
  var waited = 0
  var asked: UInt8 = 0
  mutating func setPattern(_ pattern: UInt32, scrambled: Bool) {}
  mutating func wait(microseconds: Int) { waited += microseconds }
  mutating func transfer(_ r: AUXRequest) throws(AUXError) -> (AUXReply, [UInt8]) {
    guard r.isRead else { return (.ack, []) }
    asked ^= 1
    var bytes = [UInt8](repeating: 0, count: r.count)
    if r.address == 0x202 { bytes[4] = asked | asked << 4; bytes[5] = bytes[4] }
    return (.ack, bytes)
  }
}

/// DPCD 0x00E is the sink's byte: DisplayPort's longest interval is 16 ms
/// (4), and training runs on the engine's driver's call.
@Test func trainingsWaitsAreBoundedWhateverTheSinkSays() throws {
  var sink = SlowSink()
  var caps = [UInt8](repeating: 0, count: 16)
  caps[0xE] = 0x7F
  let result = try sink.train(rate: 0x14, lanes: 4, caps: caps, enhancedFraming: false, downspread: false)
  #expect(!result.trained)
  #expect(sink.waited <= 40 * 16_000, "\(sink.waited) us of waits, \(result.tries) tries")
}

/// I2C-over-AUX lets a sink ACK a read with fewer bytes than asked: the rest
/// is asked for.
private struct PartialSink: AUXChannel {
  var at = 0
  mutating func transfer(_ r: AUXRequest) throws(AUXError) -> (AUXReply, [UInt8]) {
    guard r.kind == .i2cRead, r.count > 0 else { return (.ack, []) }
    let n = min(r.count, 8)
    var out: [UInt8] = []
    for _ in 0..<n {
      out.append(at == 0 || at == 7 ? 0 : at < 8 ? 0xFF : 0)
      at += 1
    }
    return (.ack, out)
  }
}

@Test func aPartialI2CReadIsContinued() {
  var sink = PartialSink()
  let edid = try? sink.readEDID()
  #expect(edid?.count == 128)
}
