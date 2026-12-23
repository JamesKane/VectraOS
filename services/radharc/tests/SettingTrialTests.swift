// SPDX-License-Identifier: BSD-3-Clause

// The clock of settings on trial: when one ends by itself, what starts its
// time again, and that it is ended once.

import Testing

@testable import Radharc

@Test func aTrialEndsByItself() {
  var t = SettingTrial()
  t.note([], now: 5)
  #expect(t.deadline == nil)
  let none = t.expire(.max)
  t.note(["Appearance:Scale=300"], now: 100)
  let early = t.expire(99 + SettingTrial.allowed)
  #expect(!none && !early)
  // Read again, as another setting changes: no more time for it.
  t.note(["Appearance:Scale=300"], now: 5_000)
  #expect(t.deadline == 100 + SettingTrial.allowed)
  // Another value: its own time.
  t.note(["Appearance:Scale=250"], now: 6_000)
  #expect(t.deadline == 6_000 + SettingTrial.allowed)
  // Confirmed: nothing to end.
  t.note([], now: 7_000)
  let ended = t.escape()
  #expect(!ended && t.deadline == nil)
  t.note(["Appearance:Scale=300"], now: 8_000)
  let due = t.expire(8_000 + SettingTrial.allowed)
  #expect(due && t.expired == 1 && t.escaped == 0)
}

@Test func aTrialIsEndedOnce() {
  var t = SettingTrial()
  t.note(["Appearance:Theme=mine"], now: 0)
  let first = t.escape(), again = t.escape(), late = t.expire(.max)
  #expect(first && !again && !late && t.escaped == 1 && t.expired == 0)
  // Still there until it is removed: not begun again by being read.
  t.note(["Appearance:Theme=mine"], now: 10)
  #expect(t.deadline == nil)
  // Removed, then tried again.
  t.note([], now: 20)
  t.note(["Appearance:Theme=mine"], now: 30)
  #expect(t.deadline == 30 + SettingTrial.allowed)
}
