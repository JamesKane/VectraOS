// SPDX-License-Identifier: BSD-3-Clause

// A write to Settings asked and not yet stored holds off what reads the same area: the late event for an earlier write
// (a theme load's) must not move the scale back to what Settings held before `ctl scale` was stored.

@testable import Radharc
import Testing

private let scaleAreas = ["Appearance", "Outputs"]

@Test func aSettleWhileTheScaleWriteIsQueuedIsHeldOff() {
  var w = PendingWrites()
  w.asked("Appearance")  // the theme load's write, stored; its event is still on its way
  w.finished("Appearance")
  w.asked("Appearance")  // `ctl scale 150`: in memory, its write queued
  #expect(w.holds(scaleAreas))
  w.finished("Appearance")  // the write is stored, its own event not yet seen
  #expect(!w.holds(scaleAreas))
}

@Test func aSettleThatReadAcrossAWriteIsHeldOff() {
  var w = PendingWrites()
  let readAt = w.generation  // the late event's settle reads Appearance:Scale: the old value
  w.asked("Appearance")  // `ctl scale 150` queues its write
  #expect(!w.allows(readAt: readAt, of: scaleAreas))
  w.finished("Appearance")
  #expect(!w.allows(readAt: readAt, of: scaleAreas))  // stored since the read: still the old value in hand
  #expect(w.allows(readAt: w.generation, of: scaleAreas))  // the write's own event reads the new one
}

@Test func aWriteToAnotherAreaHoldsNothingOff() {
  var w = PendingWrites()
  w.asked("Frames")
  #expect(!w.holds(scaleAreas) && w.holds(["Frames"]))
  w.asked("Outputs")
  w.finished("Frames")
  #expect(w.holds(scaleAreas) && !w.holds(["Frames"]))
}
