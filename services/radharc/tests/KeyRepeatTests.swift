// SPDX-License-Identifier: BSD-3-Clause

// A held key's repeat (KeyRepeat.swift): its delay and rate, who repeats,
// when it stops, and that with nothing held there is nothing to wake for;
// and the layout's typed character, which a window's key event carries.

import Kbdfs
import Radharc
import TDUnicode
import Testing

func down(_ code: UInt16, mods: UInt16 = 0, time: Int64 = 0) -> InputEvent {
  InputEvent(kind: .keyDown, code: code, modifiers: mods, character: 0x61, time: time)
}
func up(_ code: UInt16) -> InputEvent { InputEvent(kind: .keyUp, code: code) }

let ms: Int64 = 1_000_000

@Test func aHeldKeyRepeatsAfterTheDelayAtTheRate() {
  var r = KeyRepeat(delayMs: 400, rate: 20)  // every 50 ms
  let v2 = r.take(now: 10_000 * ms)
  #expect(r.deadline == nil && v2.isEmpty)  // nothing held: nothing due, ever
  r.note(down(4), now: 1000 * ms)
  #expect(r.deadline == 1400 * ms)
  let v4 = r.take(now: 1399 * ms)
  #expect(v4.isEmpty)  // not before the delay
  let first = r.take(now: 1400 * ms)
  #expect(first.count == 1 && first[0].kind == .keyDown && first[0].code == 4 && first[0].flags & InputEvent.isRepeat != 0)
  #expect(r.deadline == 1450 * ms)
  // Late by three intervals: the missed repeats are made up, in order.
  let late = r.take(now: 1600 * ms)
  #expect(late.map(\.time) == [1450 * ms, 1500 * ms, 1550 * ms, 1600 * ms])
  #expect(r.deadline == 1650 * ms)
  // A stall far past the limit isn't a burst: it starts again from now.
  let stalled = r.take(now: 9000 * ms)
  #expect(stalled.count == 4 && r.deadline == 9050 * ms)
}

@Test func releasingTheKeyStopsItAndNothingMoreIsDue() {
  var r = KeyRepeat(delayMs: 300, rate: 10)
  r.note(down(4), now: 0)
  let v6 = r.take(now: 300 * ms)
  #expect(v6.count == 1)
  let v8 = r.note(up(4), now: 350 * ms)
  #expect(v8)
  let v10 = r.take(now: 10_000 * ms)
  #expect(r.deadline == nil && v10.isEmpty)
  // A release of some other key changes nothing; a repeat's own event isn't a press.
  r.note(down(5), now: 400 * ms)
  let v12 = r.note(up(4), now: 410 * ms)
  #expect(!v12 && r.deadline == 700 * ms)
  var again = down(5)
  again.flags = InputEvent.isRepeat
  let v14 = r.note(again, now: 500 * ms)
  #expect(!v14 && r.deadline == 700 * ms)
}

@Test func theLastKeyPressedRepeatsAndModifiersNeverDo() {
  var r = KeyRepeat(delayMs: 300, rate: 10)
  r.note(down(4), now: 0)
  r.note(down(5), now: 100 * ms)  // b takes over: its delay runs from its press
  #expect(r.deadline == 400 * ms)
  let v16 = r.take(now: 400 * ms)
  #expect(v16.map(\.code) == [5])
  // Releasing the first key, still down, changes nothing; the repeating key's release ends it.
  r.note(up(4), now: 450 * ms)
  #expect(r.deadline != nil)
  r.note(up(5), now: 460 * ms)
  #expect(r.deadline == nil)
  // Shift, Control, Caps Lock and Num Lock never repeat, and don't stop a key that does.
  for usage: UInt16 in [0xE1, 0xE0, 0xE6, 0x39, 0x53, 0x47] {
    var m = KeyRepeat(delayMs: 300, rate: 10)
    m.note(down(usage), now: 0)
    #expect(m.deadline == nil, "usage \(usage)")
  }
  r.note(down(4), now: 0)
  r.note(down(0xE1, mods: InputEvent.Modifier.shift), now: 50 * ms)
  #expect(r.deadline == 300 * ms)
  // The modifiers held now are the repeat's.
  let v18 = r.take(now: 300 * ms)
  #expect(v18.map(\.modifiers) == [InputEvent.Modifier.shift])
  r.note(up(0xE1), now: 310 * ms)
  let v20 = r.take(now: 400 * ms)
  #expect(v20.map(\.modifiers) == [0])
}

@Test func theDelayAndRateAreKeptWithinSettingsRanges() {
  var r = KeyRepeat(delayMs: 5, rate: 1000)
  #expect(r.delay == 150 * ms && r.interval == 1_000_000_000 / 60)
  r.set(delayMs: 99_999, rate: 0)
  #expect(r.delay == 2000 * ms && r.interval == 500 * ms)
}

@Test func aPressCarriesWhatItTypedByTheLayout() {
  var k = KeyboardDecoder()
  // a, then Shift held and a again: `c` follows each press with the rune typed.
  let shift = UTF8Text.encode(KeyRune.shift)
  var bytes: [UInt8] = [UInt8(ascii: "k"), UInt8(ascii: "a"), 0, UInt8(ascii: "c"), UInt8(ascii: "a"), 0, UInt8(ascii: "K"), 0]
  bytes += [UInt8(ascii: "k")] + shift + [0]
  bytes += [UInt8(ascii: "k")] + shift + [UInt8(ascii: "a"), 0, UInt8(ascii: "c"), UInt8(ascii: "A"), 0]
  let events = k.decode(bytes, time: 1).filter { $0.kind == .keyDown }
  #expect(events.map(\.ax) == [0x61, 0, 0x41])  // a, Shift (nothing typed), A
  // A layout's keymap moves the usage a rune comes from: German's z is where US's y is.
  var de = KeyboardDecoder()
  de.use(Keymap.de)
  let z = de.decode([UInt8(ascii: "k"), UInt8(ascii: "z"), 0, UInt8(ascii: "c"), UInt8(ascii: "z"), 0], time: 1)
  #expect(z.first?.code == 0x1C && z.first?.ax == 0x7A)
  var us = KeyboardDecoder()
  let y = us.decode([UInt8(ascii: "k"), UInt8(ascii: "z"), 0], time: 1)
  #expect(y.first?.code == 0x1D)
  // AltGr isn't Alt: it is how a layout types @ or a bracket, which an app must still receive.
  var g = KeyboardDecoder()
  let altgr = UTF8Text.encode(KeyRune.altgr)
  let at = g.decode([UInt8(ascii: "k")] + altgr + [0, UInt8(ascii: "k")] + altgr + [UInt8(ascii: "q"), 0], time: 1)
  #expect(at.last?.modifiers == 0)
}

/// A repeat is for the window the key went down in: the focus moving, a window going, or the prompt or lock
/// taking the keys ends it, and nothing is due after.
@Test func aRepeatEndsWhenItsWindowLosesTheFocusOrTheKeysAreTaken() {
  var r = KeyRepeat(delayMs: 300, rate: 10)
  r.note(down(4), now: 0)
  r.window = 7
  let stays = r.permits(focused: 7, taken: false)
  #expect(stays && r.deadline != nil)
  let moved = r.permits(focused: 8, taken: false)  // focus moved
  #expect(!moved && r.deadline == nil && r.take(now: 10_000 * ms).isEmpty)
  r.note(down(4), now: 0)
  r.window = 7
  let taken = r.permits(focused: 7, taken: true)  // a prompt or the lock
  #expect(!taken && r.deadline == nil)
  r.note(down(4), now: 0)  // went down in no window: nothing repeats
  r.window = 0
  let none = r.permits(focused: 7, taken: false)
  #expect(!none && r.deadline == nil)
  let was = r.cancel()
  #expect(!was)
}
