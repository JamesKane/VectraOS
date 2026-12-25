// SPDX-License-Identifier: BSD-3-Clause

// Windows tiled to parts of the screen, and zoomed: one state, and what ends it.

import Radharc
import Testing

private func framed(_ w: SceneWindow) -> [Int] { [w.frame.x, w.frame.y, w.frame.maxX, w.frame.maxY] }

@Test func thePartsMeetAndFillWhatZoomDoes() {
  let s = Scene(width: 1201, height: 801)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  _ = s.zoom(w.id)
  let whole = framed(w)
  func at(_ p: ScreenPart) -> [Int] {
    _ = s.fill(w.id, p)
    #expect(w.part == p && w.zoomed)
    return framed(w)
  }
  let (l, r) = (at(.left), at(.right))
  #expect(whole == [0, 0, 1201, 801] && l == [0, 0, 600, 801] && r == [600, 0, 1201, 801])
  let (a, b, c) = (at(.leftThird), at(.middleThird), at(.rightThird))
  #expect(a[0] == 0 && a[2] == b[0] && b[2] == c[0] && c[2] == 1201)
  #expect(at(.leftTwoThirds) == [0, 0, b[2], 801] && at(.rightTwoThirds) == [b[0], 0, 1201, 801])
  let (tl, br) = (at(.topLeft), at(.bottomRight))
  #expect(tl == [0, 0, 600, 400] && br == [600, 400, 1201, 801])
  #expect(at(.topRight)[1] == 0 && at(.bottomLeft) == [0, 400, 600, 801])
}

@Test func theSamePartAgainPutsItBack() {
  let s = Scene(width: 1200, height: 800)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  let before = w.content
  _ = s.fill(w.id, .left)
  // To another part, and zoomed, it goes back to where it was at first.
  _ = s.fill(w.id, .topRight)
  _ = s.zoom(w.id)
  #expect(w.zoomed && w.part == .whole)
  #expect(s.zoom(w.id)?.contains(.configure(window: w.id, width: 300, height: 200, seq: 5, focused: true)) == true)
  #expect(w.content == before && !w.zoomed)
}

@Test func draggedByItsTabItHasItsSizeBack() {
  let s = Scene(width: 1200, height: 800)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  _ = s.fill(w.id, .right)
  _ = s.moveTo(w.tab.x + w.tab.width / 2, w.tab.y + 4)
  _ = s.button(down: true)
  // A press that moves nothing leaves it.
  _ = s.button(down: false)
  #expect(w.zoomed)
  _ = s.button(down: true)
  let effects = s.moveTo(s.pointer.x - 100, s.pointer.y + 100)
  #expect(!w.zoomed && w.content.width == 300 && w.content.height == 200 && effects.count == 1)
  #expect(w.tab.contains(s.pointer.x, s.pointer.y))
  #expect(s.moveTo(s.pointer.x - 10, s.pointer.y).isEmpty)
  _ = s.button(down: false)
  // It stays there when the screen changes.
  _ = s.fill(w.id, .left)
  _ = s.move(w.id, x: 200, y: 200)
  _ = s.resize(width: 1300, height: 800)
  #expect(w.content.x == 200)
}

@Test func resizedItKeepsItsNewSize() {
  let s = Scene(width: 1200, height: 800)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  _ = s.fill(w.id, .left)
  _ = s.moveTo(w.content.maxX + 1, w.content.y + 300)
  _ = s.button(down: true)
  _ = s.moveTo(s.pointer.x + 50, s.pointer.y)
  _ = s.button(down: false)
  #expect(!w.zoomed && w.frame.x == 0 && w.frame.maxX == 650)
  _ = s.fill(w.id, .left)
  _ = s.resize(w.id, width: 320, height: 240)
  #expect(!w.zoomed)
}

@Test func aTileFollowsTheScreenTheScaleAndTheMenuBar() {
  let s = Scene(width: 1200, height: 800)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  _ = s.fill(w.id, .right)
  _ = s.resize(width: 1600, height: 900)
  #expect(framed(w) == [800, 0, 1600, 900])
  _ = s.setMenuBar(height: 24)
  #expect(framed(w) == [800, 24, 1600, 900])
  _ = s.setMenuBar(height: 0)
  let (bar, _) = s.open(title: "deskbar", width: 160, height: 60)
  _ = s.setPanel(bar.id, true)
  _ = s.place(bar.id, x: 1440, y: 0)
  // Its half is of what the panel leaves, as zoom's whole is.
  _ = s.fill(w.id, .left)
  _ = s.fill(w.id, .right)
  let right = framed(w)
  _ = s.zoom(w.id)
  #expect(framed(w)[2] == right[2] && w.frame.intersection(bar.frame).isEmpty)
}

@Test func aWindowThatCanNotHaveAPartIsLeft() {
  let s = Scene(width: 1200, height: 800)
  let (w, _) = s.open(title: "a", width: 700, height: 200)
  let before = w.content
  _ = s.setLimits(w.id, flags: 0, minWidth: 650, minHeight: 100)
  #expect(!s.canFill(w, .left) && s.canFill(w, .leftTwoThirds))
  #expect(s.fill(w.id, .left) == [] && w.content == before)
  _ = s.setLimits(w.id, flags: WindowLimits.notResizable, minWidth: 0, minHeight: 0)
  #expect(!s.canFill(w, .left))
  _ = s.setLimits(w.id, flags: 0, minWidth: 0, minHeight: 0)
  _ = s.setMode(1, .tile)
  #expect(!s.canFill(w, .left) && s.fill(w.id, .left) == [] && s.fill(99, .left) == nil)
}

@Test func thePartsWordsAreTheirOwn() {
  for p in ScreenPart.allCases { #expect(ScreenPart(word: p.rawValue) == p) }
  #expect(ScreenPart(word: "middle") == nil)
}
