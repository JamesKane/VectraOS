// SPDX-License-Identifier: BSD-3-Clause

// A window's input: the ring carries events in order, says when to ring,
// and drops what doesn't fit; /dev/kbd's and /dev/mouse's messages become
// key, pointer, button and wheel events.

import Kbdfs
import Radharc
import TDUnicode
import Testing

@Test func theRingCarriesEventsAndSaysWhenToRing() {
  let bytes = UnsafeMutableRawPointer.allocate(byteCount: WindowInput.size, alignment: 64)
  defer { bytes.deallocate() }
  bytes.initializeMemory(as: UInt8.self, repeating: 0, count: WindowInput.size)
  #expect(unsafe WindowInput.create(bytes))
  var producer = unsafe InputProducer(attaching: bytes)!
  var consumer = unsafe InputConsumer(attaching: bytes, size: WindowInput.size)!
  var popped = consumer.pop()
  #expect(popped == nil)
  let maySleep = consumer.prepareSleep()
  #expect(maySleep)  // empty: it may sleep
  let e = InputEvent(kind: .keyDown, code: 4, modifiers: 1, character: 0x61, time: 7)
  var ring = producer.push(e)
  #expect(ring)  // it sleeps: ring
  consumer.endSleep()
  ring = producer.push(InputEvent(kind: .keyUp, code: 4))
  #expect(!ring)  // awake: don't
  popped = consumer.pop()
  #expect(popped == e)
  popped = consumer.pop()
  #expect(popped?.kind == .keyUp)
  popped = consumer.pop()
  #expect(popped == nil)
  for _ in 0..<WindowInput.slots + 3 { _ = producer.push(e) }
  // The last slot is the marker's: 255 events fit, and the 4 after them are dropped and counted.
  let dropped = producer.dropped
  #expect(dropped == 4 && producer.lost == 1)
}

func withRing(_ body: (inout InputProducer, inout InputConsumer) -> Void) {
  let bytes = UnsafeMutableRawPointer.allocate(byteCount: WindowInput.size, alignment: 64)
  defer { bytes.deallocate() }
  bytes.initializeMemory(as: UInt8.self, repeating: 0, count: WindowInput.size)
  _ = unsafe WindowInput.create(bytes)
  var producer = unsafe InputProducer(attaching: bytes)!
  var consumer = unsafe InputConsumer(attaching: bytes, size: WindowInput.size)!
  body(&producer, &consumer)
}

/// A full ring never loses a release without saying so: the marker comes in order after what fit, then the
/// events that follow once the client has read enough.
@Test func aDroppedReleaseIsFollowedByALostMarker() {
  withRing { producer, consumer in
  _ = producer.push(InputEvent(kind: .buttonDown, code: 1))
  for _ in 0..<WindowInput.slots * 2 { _ = producer.push(InputEvent(kind: .pointerMotion, x: 1)) }
  _ = producer.push(InputEvent(kind: .buttonUp, code: 1))  // dropped
  #expect(producer.dropped > 0 && producer.lost == 1)
  var kinds: [InputEvent.Kind] = []
  while let e = consumer.pop() { kinds.append(e.kind) }
  #expect(kinds.count == WindowInput.slots && kinds.first == .buttonDown && kinds.last == .lost)
  #expect(!kinds.contains(.buttonUp) && kinds.filter { $0 == .lost }.count == 1)
  // Room again: events flow, after the marker.
  _ = producer.push(InputEvent(kind: .keyDown, code: 4))
  #expect(consumer.pop()?.kind == .keyDown && consumer.pop() == nil && producer.lost == 1)
  }
}

/// The prompt or the lock taking the input is a marker too, once while it is unread, and an old client skips it.
@Test func takingTheInputAwayIsALostMarkerOnce() {
  withRing { producer, consumer in
  _ = producer.push(InputEvent(kind: .keyDown, code: 4))
  _ = producer.takeAway(time: 9)
  #expect(consumer.pop()?.kind == .keyDown)
  #expect(consumer.pop()?.kind == .lost && consumer.pop() == nil)
  #expect(producer.lost == 1 && producer.dropped == 0)
  }
}

@Test func keysComeFromWhatIsHeld() {
  var k = KeyboardDecoder()
  // Shift down, a down (the `c` typed is skipped), a up, Shift up.
  let shift = UTF8Text.encode(KeyRune.shift)
  var bytes: [UInt8] = [UInt8(ascii: "k")] + shift + [0]
  bytes += [UInt8(ascii: "k")] + shift + [UInt8(ascii: "a"), 0, UInt8(ascii: "c"), UInt8(ascii: "A"), 0]
  bytes += [UInt8(ascii: "K")] + shift + [0, UInt8(ascii: "K"), 0]
  let events = k.decode(bytes, time: 5)
  #expect(events.map(\.kind) == [.keyDown, .keyDown, .keyUp, .keyUp])
  #expect(events.map(\.code) == [0xE1, 0x04, 0x04, 0xE1])
  #expect(events[1].character == 0x61 && events[1].modifiers == InputEvent.Modifier.shift)
  #expect(events[0].character == 0 && events[3].modifiers == 0)
  #expect(k.held.isEmpty)
  // An arrow is the main block's, not the keypad's.
  #expect(k.usage(of: KeyRune.up) == 0x52)
}

@Test func thePointerButtonsAndWheelComeFromMessages() {
  func message(_ x: Int, _ y: Int, _ b: Int, _ ms: Int) -> [UInt8] {
    func field(_ v: Int) -> [UInt8] {
      let digits = Array(String(v).utf8)
      return [UInt8](repeating: 0x20, count: 11 - digits.count) + digits + [0x20]
    }
    return [UInt8(ascii: "m")] + field(x) + field(y) + field(b) + field(ms)
  }
  #expect(message(1, 2, 3, 4).count == 49)
  var m = MouseDecoder()
  var e = m.decode(message(40, 30, 0, 10))
  #expect(e == [InputEvent(kind: .pointerAbsolute, x: 40, y: 30, time: 10_000_000)])
  e = m.decode(message(40, 30, 4, 11))  // the right button: 2
  #expect(e.map(\.kind) == [.buttonDown] && e[0].code == 2 && e[0].x == 40)
  e = m.decode(message(41, 30, 4 | 8, 12))  // moved, and a notch up
  #expect(e.map(\.kind) == [.pointerAbsolute, .wheel] && e[1].y == 1)
  e = m.decode(message(41, 30, 0, 13))  // the notch's release is nothing
  #expect(e.map(\.kind) == [.buttonUp] && e[0].code == 2)
  #expect(m.decode(Array("not a message".utf8)).isEmpty)
}

/// Review (wave 6): a key held while the layout changes comes up as the key that went down. The decoder keeps the rune it
/// went down as (`use`'s comment), but looks the usage of that rune up again in the new keymap when the key comes up, so
/// the window sees a different key released (German's y is at the usage US's z has).
@Test func aKeyHeldAcrossALayoutChangeComesUpAsTheKeyThatWentDown() throws {
  var k = KeyboardDecoder()
  let down = k.decode([UInt8(ascii: "k"), UInt8(ascii: "y"), 0], time: 1)
  #expect(down.map(\.kind) == [.keyDown] && down.first?.code == 0x1C)  // US: y is at usage 0x1C
  k.use(try #require(Keymap.named("de")))
  let up = k.decode([UInt8(ascii: "K"), 0], time: 2)
  #expect(up.map(\.kind) == [.keyUp])
  #expect(up.first?.code == 0x1C)  // the same key; today it is 0x1D, where German keeps the rune y
}

/// A read holds as many keys as came: each is taken whole, what it typed with it, before the next.
@Test func aReadOfTheKeyboardIsTakenAKeyAtATime() {
  let read = Array("kz\u{0}cz\u{0}K\u{0}kx\u{0}cx\u{0}cy\u{0}".utf8)
  #expect(KeyboardDecoder.presses(read) == ["kz\u{0}cz\u{0}", "K\u{0}", "kx\u{0}cx\u{0}cy\u{0}"].map { Array($0.utf8) })
  #expect(KeyboardDecoder.presses(Array("cq\u{0}".utf8)) == [Array("cq\u{0}".utf8)])
  #expect(KeyboardDecoder.presses([]).isEmpty)
}
