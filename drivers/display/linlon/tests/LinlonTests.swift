// SPDX-License-Identifier: BSD-3-Clause

// What bin/linlon makes of an engine's registers.

import Linlon
import Testing

@Test func theBlocksAFlipNeedsAreFoundByType() {
  // A D71's window: the GCU, then pipeline 0's LPU and layers 0-3,
  // pipeline 1's layer 4, a writeback layer, a reserved block, and each
  // pipeline's output unit and timing controller.
  var window = [Int: UInt32]()
  let blocks: [UInt32] = [
    0x0100, 0x1000, 0x1010, 0x1020, 0x1030, 0x1040, 0x1100, 0xFF00, 0x0300, 0x3100, 0x0310, 0x3110,
  ]
  for (i, b) in blocks.enumerated() { window[(i + 1) * D71.blockSize] = b }
  let layout = Layout.scan(blocks: blocks.count + 1) { window[$0] ?? 0xFF00 }
  #expect(layout.layers.count == 5)
  #expect(layout.layers[0] == Layout.Layer(pipeline: 0, index: 0, offset: 0x400))
  #expect(layout.layers[4] == Layout.Layer(pipeline: 1, index: 0, offset: 0xC00))
  #expect(layout.outputUnits == [0x1200, 0x1600])
  #expect(layout.timing == [0x1400, 0x1800])
}

@Test func theSky1sEngineIsALinlonD6() {
  // CORE_ID as the Orange Pi 6 Plus's DPU4 reads.
  #expect(D71.productName(coreID: 0x0060_0000) == "Linlon-D6")
  #expect(D71.productName(coreID: 0x0071_2000) == "Mali-D71")
  #expect(D71.productName(coreID: 0x0055_0000) == nil)
}

/// Firmware's timing, read from the registers, can be set again: its edges give the same registers.
@Test func firmwaresTimingGoesBackToItsRegisters() throws {
  // 1680x1050 at 60 Hz as VESA has it: 1680 1784 1960 2240, 1050 1053 1059 1089.
  let r = try #require(Timing.registers(hActive: 1680, hSyncStart: 1784, hSyncEnd: 1960, hTotal: 2240, vActive: 1050, vSyncStart: 1053,
                                        vSyncEnd: 1059, vTotal: 1089, hPositive: true, vPositive: false))
  let t = Timing(activeSize: r.activeSize, hIntervals: r.hIntervals, vIntervals: r.vIntervals, sync: r.sync)
  #expect(t.h == (1680, 1784, 1960, 2240) && t.v == (1050, 1053, 1059, 1089))
  let again = try #require(Timing.registers(hActive: t.h.0, hSyncStart: t.h.1, hSyncEnd: t.h.2, hTotal: t.h.3, vActive: t.v.0,
                                            vSyncStart: t.v.1, vSyncEnd: t.v.2, vTotal: t.v.3, hPositive: true, vPositive: false))
  #expect(again == r)
}

@Test func theLivePipelineIsTheGCUsActiveOutput() {
  #expect(D71.livePipeline(gcuStatus: 0x8000_0003) == 0)
  #expect(D71.livePipeline(gcuStatus: 4) == 1)
  #expect(D71.livePipeline(gcuStatus: 5) == 0)
  #expect(D71.livePipeline(gcuStatus: 0) == nil)
  #expect(D71.livePipeline(gcuStatus: 1) == nil)
  #expect(D71.modeName(3) == "output 0 active")
}

@Test func aTimingControllerReadsAsItsMode() {
  // 1080p60's CEA timing: 88/44/148 and 4/5/36.
  let t = Timing(activeSize: 1080 << 16 | 1920, hIntervals: 148 << 16 | 88, vIntervals: 36 << 16 | 4,
                 sync: 5 << 16 | 44)
  #expect(t.width == 1920 && t.height == 1080)
  #expect(t.hTotal == 2200 && t.vTotal == 1125)
  #expect(t.text == "1920x1080, total 2200x1125 (h 88/44/148, v 4/5/36)")
  #expect(refresh(frames: 30, nanoseconds: 500_500_000) == 59_940)
  #expect(refresh(frames: 0, nanoseconds: 1) == 0)
}

@Test func aModesTimingFitsTheTimingController() {
  // 1080p60 with its syncs inverted, as firmware drives them: BS_SYNC 0x0005002c.
  let r = Timing.registers(hActive: 1920, hSyncStart: 2008, hSyncEnd: 2052, hTotal: 2200, vActive: 1080,
                           vSyncStart: 1084, vSyncEnd: 1089, vTotal: 1125, hPositive: false, vPositive: false)!
  #expect(r.activeSize == 0x0438_0780 && r.sync == 0x0005_002C)
  // Read back, the same mode.
  let t = Timing(activeSize: r.activeSize, hIntervals: r.hIntervals, vIntervals: r.vIntervals, sync: r.sync)
  #expect(t.hFrontPorch == 88 && t.hBackPorch == 148 && t.vFrontPorch == 4 && t.vBackPorch == 36 && t.hTotal == 2200)
  #expect(Timing.registers(hActive: 1920, hSyncStart: 2008, hSyncEnd: 2052, hTotal: 2200, vActive: 1080, vSyncStart: 1084,
                           vSyncEnd: 1089, vTotal: 1125, hPositive: true, vPositive: true)!.sync == 0x1005_102C)
  // A back porch past 1023 doesn't fit.
  #expect(Timing.registers(hActive: 100, hSyncStart: 110, hSyncEnd: 120, hTotal: 2000, vActive: 10, vSyncStart: 11,
                           vSyncEnd: 12, vTotal: 20, hPositive: true, vPositive: true) == nil)
  #expect(hvSize(1280, 720) == 0x02D0_0500)
}

@Test func theDataPathsBlocksAreFound() {
  var window = [Int: UInt32]()
  // Pipeline 0's layer, compositor, scalers, splitter, merger, image processor, timing, output unit.
  let blocks: [UInt32] = [0x1000, 0x0200, 0x2100, 0x2110, 0x2000, 0x2200, 0x3000, 0x3100, 0x0300]
  for (i, b) in blocks.enumerated() { window[(i + 1) * D71.blockSize] = b }
  let layout = Layout.scan(blocks: blocks.count + 1) { window[$0] ?? 0xFF00 }
  #expect(layout.compositors[0] == 0x400 && layout.processors[0] == 0xE00 && layout.timing[0] == 0x1000)
  #expect(layout.scalers[0].map { $0.offset } == [0x600, 0x800] && layout.others[0].map { $0.offset } == [0xA00, 0xC00])
  #expect(D71.asInput(0x1001) == 0x1000)
  // RSTL's ip_reset for the engines are indices 19 to 23.
  #expect(isIpReset(index: 19) && isIpReset(index: 23))
  #expect(!isIpReset(index: 9) && !isIpReset(index: 24))
}

@Test func anEngineIsReadOnlyWhereItsPowerSaysOn() {
  #expect(leftAlone(power: "on\n") == nil)
  #expect(leftAlone(power: "on") == nil)
  #expect(leftAlone(power: "off\n")?.hasPrefix("off: ") == true)
  for text in ["", "unknown\n", "one\n", "on\noff\n", "ON\n", "on "] {
    #expect(leftAlone(power: text)?.hasPrefix("power unknown: ") == true, "\(text)")
  }
}

/// An engine that reads `scanned`, its registers' buffer taken over at a frame if the configuration was made valid.
private final class FakeEngine {
  var scanned = "the old image", register = "the old image"
  var valid = false, latches = true
  var status: UInt32 = 0
  /// Interrupts of other units before the latch's.
  var others = 0
  var waits = 0

  func frame() -> Bool {
    waits += 1
    if others > 0 {
      others -= 1
      status |= 0x10
      return true
    }
    guard valid, latches else { return false }
    scanned = register
    valid = false
    status |= D71.cval0
    return true
  }

  func point(at image: String) -> Bool {
    status &= ~D71.cval0
    register = image
    valid = true
    return confirmLatch(D71.cval0, wait: frame, raw: { self.status }, clear: { s, _ in self.status &= ~s }, expired: { self.waits > 5 }).latched
  }

  /// A linlon started again: what the engine read as the old memory was let go, or nil if it never was.
  func startAgain(_ found: Found = .live) -> String? {
    mayAnswer(startedAgain: true, found, replace: { point(at: "black") }) ? scanned : nil
  }
}

@Test func theOldImagesMemoryIsLetGoOnlyOnceTheEngineReadsAnother() {
  #expect(FakeEngine().startAgain() == "black")
  // Interrupts of other units are no latch.
  let busy = FakeEngine()
  busy.others = 3
  #expect(busy.startAgain() == "black" && busy.waits == 4)
  // No latch, said or silent: it is kept.
  let stuck = FakeEngine()
  stuck.latches = false
  #expect(stuck.startAgain() == nil && stuck.scanned == "the old image")
  let noisy = FakeEngine()
  noisy.latches = false
  noisy.others = 100
  #expect(noisy.startAgain() == nil)
  // A latch of before isn't this one's.
  let stale = FakeEngine()
  stale.latches = false
  stale.status = D71.cval0
  #expect(stale.startAgain() == nil)
  // An engine nobody can tell of keeps it too; one that reads nothing doesn't.
  #expect(FakeEngine().startAgain(.unknown) == nil)
  #expect(FakeEngine().startAgain(.dark) != nil && FakeEngine().startAgain(.idle) != nil)
}

@Test func theFirstLinlonReplacesNothing() {
  for found in [Found.dark, .idle, .unknown, .live] {
    var asked = false
    #expect(mayAnswer(startedAgain: false, found, replace: { asked = true; return false }))
    #expect(!asked)
  }
}

@Test func aModeSetTurnsOffOnlyTheInputsABlockHas() {
  // The Sky1's pipeline 0 (02 §2.17): the splitter at 0x1000, the scalers at 0x1200 and 0x1400, the merger at 0x1600.
  let window: [Int: UInt32] = [0x1000: 0x2000, 0x1200: 0x2100, 0x1400: 0x2110, 0x1600: 0x2200]
  let layout = Layout.scan(blocks: 39) { window[$0] ?? 0xFF00 }
  let writes = (layout.scalers[0] + layout.others[0]).flatMap { $0.off }
  // Scaler 0's 0x1284, a second input it doesn't have, is refused by the interconnect.
  #expect(writes == [0x12D0, 0x1280, 0x14D0, 0x1480, 0x10D0, 0x1080, 0x16D0, 0x1680, 0x1684])
}

@Test func aTimingControllerThatWasResetHoldsNoMode() {
  #expect(!Timing(activeSize: 0, hIntervals: 0, vIntervals: 0, sync: 0).isMode)
  // The board's 1680x1050, as firmware leaves it.
  #expect(Timing(activeSize: 0x041A_0690, hIntervals: 0x0068_0118, vIntervals: 0x001E_0003, sync: 0x0006_00B0).isMode)
}

@Test func aRunningTimingIsKeptOnlyWhereItIsTheModes() {
  // The board's: the monitor's preferred 1680x1050 at 146250 kHz, which is what firmware runs.
  let mode = Timing.registers(hActive: 1680, hSyncStart: 1960, hSyncEnd: 2136, hTotal: 2240, vActive: 1050, vSyncStart: 1053,
                              vSyncEnd: 1059, vTotal: 1089, hPositive: false, vPositive: false)!
  let held = HeldTiming(activeSize: 0x041A_0690, hIntervals: 0x0068_0118, vIntervals: 0x001E_0003, sync: 0x0006_00B0, control: 3)
  func differs(_ rate: UInt32? = 146_250_000, _ change: (inout HeldTiming) -> Void = { _ in }) -> Bool {
    var h = held
    change(&h)
    return h.differs(from: mode, clock: 146_250, rate: rate) != nil
  }
  #expect(!differs())
  // The clock as the platform rounds it, and up to half a percent off; not past it, and not one that can't be read.
  #expect(!differs(146_000_000) && !differs(146_981_250) && !differs(145_518_750))
  #expect(differs(146_981_251) && differs(145_518_749) && differs(148_500_000) && differs(0) && differs(nil))
  // Any field, but not a sync's polarity.
  #expect(differs { $0.activeSize = 0x0438_0780 })
  #expect(differs { $0.hIntervals += 1 } && differs { $0.vIntervals += 1 } && differs { $0.sync += 1 })
  #expect(!differs { $0.sync |= D71.hSyncPositive } && !differs { $0.sync |= D71.vSyncPositive })
  var other = held
  other.sync |= D71.vSyncPositive
  let same = held.samePolarity(mode.sync), not = other.samePolarity(mode.sync)
  #expect(same && !not)
  // Off, or two pixels a clock (bits 22:21).
  #expect(differs { $0.control = 0 } && differs { $0.control = 1 } && differs { $0.control |= 1 << 21 })
}

/// Every block type's inputs, by the table (02 §2.2), and no register outside them reached by what turns one off.
@Test func aBlocksTypeSaysWhichInputsItHas() {
  let table: [(type: UInt32, registers: [Int])] = [
    (0x10, []), (0x11, [0x80]), (0x02, [0x80, 0x84, 0x88, 0x8C, 0x90]), (0x21, [0x80]), (0x20, [0x80]), (0x22, [0x80, 0x84]),
    (0x30, [0x80, 0x84]), (0x31, []),
    // None that this driver knows of: the control units, the tables, a reserved slot.
    (0x00, []), (0x01, []), (0x03, []), (0x05, []), (0x06, []), (0x08, []), (0x32, []), (0x40, []), (0xFF, []),
  ]
  for t in table {
    #expect(BlockInfo.inputRegisters(t.type) == t.registers, "type \(t.type)")
    #expect(Bypassed(offset: 0x1200, type: t.type).off == [0x12D0] + t.registers.map { 0x1200 + $0 }, "type \(t.type)")
  }
}
