// SPDX-License-Identifier: BSD-3-Clause

// kbdfs's keys and console (D83), as kbdfs(8) describes them: kbd's `k`,
// `K` and `c` messages, cons's cooked lines and raw runes, kbmap's text,
// and kbdin's messages.

import Kbdfs
import Testing

func press(_ k: Keyboard, _ usages: UInt8...) { for u in usages { k.kbin([u, 1, u, 0]) } }

func messages(_ bytes: [UInt8]) -> [String] {
  bytes.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
}

let shiftRune = String(Character(Unicode.Scalar(KeyRune.shift)!))

@Test func kbdSaysWhatIsHeldAndWhatWasTyped() {
  let k = Keyboard()
  k.kbdOpen = 1
  press(k, 0x04)  // a
  #expect(messages(k.takeKbd(256) ?? []) == ["ka", "ca", "K"])
  // Shift held: the button unshifted, the rune shifted.
  k.kbin([0xE1, 1, 0x04, 1, 0x04, 0, 0xE1, 0])
  #expect(messages(k.takeKbd(256) ?? []) == ["k" + shiftRune, "k" + shiftRune + "a", "cA", "K" + shiftRune, "K"])
  #expect(k.takeKbd(256) == nil)
  // A read too small for a message gets as many whole ones as fit.
  press(k, 0x05)
  #expect(messages(k.takeKbd(6) ?? []) == ["kb", "cb"])
  #expect(messages(k.takeKbd(6) ?? []) == ["K"])
}

@Test func consCooksLines() {
  var echoed: [UInt8] = []
  let k = Keyboard(echo: { echoed += $0 })
  press(k, 0x0B, 0x0C)  // h i
  #expect(k.takeCons(64) == nil)  // no line yet
  press(k, 0x28)  // Enter
  #expect(k.takeCons(64) == Array("hi\n".utf8))
  #expect(echoed == Array("hi\n".utf8))
  // ^H erases a character; reads take a line in parts.
  press(k, 0x0B, 0x1B, 0x2A, 0x0C, 0x28)  // h x Backspace i Enter
  #expect(k.takeCons(2) == Array("hi".utf8) && k.takeCons(64) == Array("\n".utf8))
  // ^U the line, ^W a word (Ctl held), ^D the input's end.
  k.kbin([0x04, 1, 0x04, 0, 0x2C, 1, 0x2C, 0, 0x05, 1, 0x05, 0])  // a, space, b
  k.kbin([0xE0, 1, 0x1A, 1, 0x1A, 0, 0xE0, 0])  // ^W
  press(k, 0x06, 0x28)  // c Enter
  #expect(k.takeCons(64) == Array("ac\n".utf8))  // ^W takes the space before the word too, as lineproc does
  k.kbin([0xE0, 1, 0x07, 1, 0x07, 0, 0xE0, 0])  // ^D on an empty line
  #expect(k.takeCons(64) == [])
  #expect(k.takeCons(64) == nil)
}

@Test func kdelFlushesTheLineAndInterrupts() {
  var interrupts = 0
  let k = Keyboard(interrupt: { interrupts += 1 })
  press(k, 0x0B, 0x4C, 0x0C, 0x28)  // h Delete i Enter
  #expect(interrupts == 1)
  #expect(k.takeCons(64) == Array("i\n".utf8))
  // Raw, Delete is a rune like any other.
  #expect(k.control("rawon"))
  press(k, 0x4C)
  #expect(interrupts == 1 && k.takeCons(64) == [0x7F])
}

@Test func rawConsAndKbdTakeRunesAsTheyCome() {
  let k = Keyboard()
  #expect(k.control("rawon") && k.raw)
  press(k, 0x04, 0x2A)
  #expect(k.takeCons(64) == [0x61, 0x08])
  k.consctlOpen = 1
  k.consctlClosed()
  #expect(!k.raw)  // the last consctl closed: cooked again
  #expect(!k.control("bogus"))
  // While kbd is open, cons hears nothing.
  k.kbdOpen = 1
  press(k, 0x04, 0x28)
  #expect(k.takeCons(64) == nil)
}

@Test func theKeypadMovesWithoutNumLock() {
  let k = Keyboard()
  k.kbdOpen = 1
  press(k, 0x60)  // KP8
  #expect(messages(k.takeKbd(256) ?? []).last == "K")
  #expect(k.takeKbd(256) == nil)
  press(k, 0x53, 0x60)  // NumLock, KP8
  #expect(messages(k.takeKbd(256) ?? []).contains("c8"))
}

@Test func kbmapReadsAndWritesByUsage() {
  var m = Keymap.us
  let lines = m.text.split(separator: "\n")
  #expect(lines.count == 7 * 256)
  #expect(lines[4] == "       none           4          97")  // a
  #expect(lines[256 + 4] == "      shift           4          65")  // A
  let applied = m.apply("# a comment\n\nnone 4 'b\nshift 0x04 66\nctl 4 ^B\n")
  #expect(applied)
  #expect(m[.none, 4] == 0x62 && m[.shift, 4] == 0x42 && m[.ctl, 4] == 0x02)
  let bad = [m.apply("none 4\n"), m.apply("nowhere 4 5\n"), m.apply("none 300 5\n")]
  #expect(bad == [false, false, false])
  let byNumber = m.apply("3 4 0x7f\n")  // a layer by number
  #expect(byNumber && m[.ctl, 4] == 0x7F)
}

@Test func kbdinTypesForSomeoneElse() {
  let k = Keyboard()
  k.kbdin(Array("rh\0Rh\0ci\0".utf8) + Array("c\n\0".utf8))
  #expect(k.takeCons(64) == Array("hi\n".utf8))
  k.kbdOpen = 1
  k.kbdin(Array("kx\0".utf8))
  #expect(messages(k.takeKbd(64) ?? []) == ["kx"])
}

/// What the keys at `usages` type on `k` (raw), shifted or with AltGr held.
func typedBy(_ k: Keyboard, _ usages: [UInt8], shift: Bool = false, altgr: Bool = false) -> String {
  var out: [UInt8] = []
  for u in usages {
    if shift { k.kbin([0xE1, 1]) }
    if altgr { k.kbin([0xE6, 1]) }
    k.kbin([u, 1, u, 0])
    if altgr { k.kbin([0xE6, 0]) }
    if shift { k.kbin([0xE1, 0]) }
    out += k.takeCons(64) ?? []
  }
  return String(decoding: out, as: UTF8.self)
}

@Test func aLayoutChangesWhatTheSameKeysType() {
  let k = Keyboard()
  _ = k.control("rawon")
  // US: Y then Z; shifted 2 and shifted quote.
  #expect(typedBy(k, [0x1C, 0x1D]) == "yz")
  #expect(typedBy(k, [0x1F, 0x34], shift: true) == "@\"")
  #expect(k.layout == "us")
  // German: Y and Z swap, shifted 2 is a double quote, ä is on the quote key, AltGr Q is @.
  #expect(k.setLayout("de") && k.layout == "de")
  #expect(typedBy(k, [0x1C, 0x1D]) == "zy")
  #expect(typedBy(k, [0x1F], shift: true) == "\"")
  #expect(typedBy(k, [0x34]) == "ä" && typedBy(k, [0x14], altgr: true) == "@")
  // British: shifted 3 is the pound sign, shifted quote is @.
  #expect(k.setLayout("uk"))
  #expect(typedBy(k, [0x20], shift: true) == "£" && typedBy(k, [0x34], shift: true) == "@")
  #expect(typedBy(k, [0x1C, 0x1D]) == "yz")
  // A layout kbdfs hasn't is refused and changes nothing.
  #expect(!k.setLayout("fr") && k.layout == "uk")
  #expect(typedBy(k, [0x20], shift: true) == "£")
  // A kbmap write changes a key; a layout then loads its map whole.
  #expect(k.map.apply("none 4 'x\n") && typedBy(k, [0x04]) == "x")
  #expect(k.setLayout("us") && typedBy(k, [0x04]) == "a")
}

@Test func everyLayoutIsCompleteAndDistinct() {
  for name in Keymap.layouts {
    let m = Keymap.named(name)
    #expect(m != nil)
    // A rune for every letter and digit, and the space, in the plain layer.
    for u in 0x04...0x27 { #expect((m?[.none, UInt8(u)] ?? 0) != 0) }
    #expect(m?[.none, 0x2C] == 0x20)
  }
  #expect(Keymap.us != Keymap.uk && Keymap.us != Keymap.de && Keymap.uk != Keymap.de)
}
