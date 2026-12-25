// SPDX-License-Identifier: BSD-3-Clause

// A menu bar the platform shows outside the window: the same bar and menus,
// laid out above the window and taking no room in it.

import GlyphAtlas
import Testing
import TextLayout
import Themes
@testable import UICore

/// A window's UI with a File and an Edit menu over a button.
struct Barred {
  var u: UI
  var invoked: [String] = []
  init(_ place: MenuBarPlace?) throws {
    u = try ui(300, 200)
    u.menuBarPlace = place
    u.declare(Action("open", label: "Open", key: .command("o")))
    u.declare(Action("cut", label: "Cut"))
  }
  mutating func frame(_ input: FrameInput = FrameInput()) {
    var input = input, n = 0
    repeat {
      u.begin(input)
      u.menuBar("bar", [MenuSpec("File", ["open"]), MenuSpec("Edit", ["cut"])])
      u.button("b", "Button")
      for a in ["open", "cut"] { while u.take(a) != nil { invoked.append(a) } }
      u.end()
      input = FrameInput(pointerX: input.pointerX, pointerY: input.pointerY)
      n += 1
    } while u.pending && n < 6
  }
}

let top = UI.key("#root")
let onScreen = MenuBarPlace(width: 1000, height: 24, screenHeight: 800)

@Test func aBarAtTheTopOfTheScreenTakesNoRoomInTheWindow() throws {
  var inside = try Barred(nil), outside = try Barred(onScreen)
  inside.frame()
  outside.frame()
  #expect(try #require(inside.u.lastRect("b", in: top)).y > 10 && outside.u.lastRect("b", in: top)?.y == 0)
  #expect(inside.u.menuBarStamp == 0 && outside.u.menuBarStamp != 0)
  let bar = try #require(outside.u.lastRect("bar", in: top))
  #expect(bar == Rect(x: 0, y: UI.menuBarTop, width: 1000, height: 23))
  // No scroll bars come of it, and it is no menu.
  #expect(outside.u.overlayAreas.isEmpty)
}

@Test func theStripIsAsTallAsTheBarInAWindow() throws {
  var inside = try Barred(nil)
  inside.frame()
  let below = try #require(inside.u.lastRect("b", in: top)).y
  let h = Float(UI.menuBarHeight(inside.u.theme))
  #expect(h >= below && h - below < 1, "\(h) for \(below)")
}

@Test func itsMenusOpenUnderItAndChoose() throws {
  var b = try Barred(onScreen)
  b.frame()
  let title = try #require(b.u.lastRect("t1", in: UI.key("bar", in: top)))
  b.frame(FrameInput(pointerX: title.x + 4, pointerY: title.y + 4))
  let stamp = b.u.menuBarStamp
  b.frame(FrameInput(pointerX: title.x + 4, pointerY: title.y + 4, down: true, pressed: true))
  #expect(b.u.menuOpen && b.u.menuBarStamp != stamp)
  let area = try #require(b.u.overlayAreas.first)
  #expect(b.u.overlayAreas.count == 1 && UI.isInMenuBar(y: area.y) && area.y > UI.menuBarTop + 10 && area.x > 0)
  // Nothing of the window itself changed.
  #expect(b.u.damage == nil)
  b.frame(FrameInput(pointerX: area.x + 20, pointerY: area.y + 14))
  b.frame(FrameInput(pointerX: area.x + 20, pointerY: area.y + 14, down: true, pressed: true))
  b.frame(FrameInput(pointerX: area.x + 20, pointerY: area.y + 14, released: true))
  #expect(b.invoked == ["cut"] && !b.u.menuOpen)
}

@Test func itsKeysAreTheSame() throws {
  for place in [nil, onScreen] {
    var b = try Barred(place)
    b.frame()
    b.frame(FrameInput(keys: [KeyPress(.escape, alt: true)]))
    #expect(b.u.menuOpen)
    b.frame(FrameInput(keys: [KeyPress(.enter)]))
    #expect(b.invoked == ["open"] && !b.u.menuOpen)
  }
}

@Test func aMenuStaysOnTheScreen() throws {
  var b = try Barred(MenuBarPlace(width: 90, height: 24, screenHeight: 800))
  b.frame()
  b.frame(FrameInput(keys: [KeyPress(.escape, alt: true)]))
  b.frame(FrameInput(keys: [KeyPress(.right)]))
  b.frame()
  #expect(try #require(b.u.overlayAreas.first).x <= 0)
}
