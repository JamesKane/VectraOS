// SPDX-License-Identifier: BSD-3-Clause

// Menu bars at the top of the screen: the strip each output keeps, whose bar
// is in it, and that no window, panel or desktop is under it.

import Testing

@testable import Radharc

/// A scene of `outputs` by scale, 1000 by 800 each, with menu bars 24 tall in the strip.
func barScene(_ scales: [Int] = [120]) -> Scene {
  let s = Scene(width: 1000 * scales.count, height: 800)
  _ = s.setOutputs(scales.enumerated().map { SceneOutput(area: SceneRect(x: 1000 * $0, y: 0, width: 1000, height: 800), scale: $1) })
  _ = s.setMenuBar(height: 24)
  return s
}

/// A window of `owner`'s that hears where its bar goes, with its bar open.
func barred(_ s: Scene, _ title: String) throws -> (window: SceneWindow, bar: SceneWindow) {
  let (w, _) = s.open(title: title, width: 300, height: 200)
  w.owner = title
  let place = try #require(s.hearBarPlace(w.id))
  #expect(place.height == 24)
  let (bar, effects) = try #require(s.openMenuBar(owner: w.id, title: title))
  #expect(effects.count == 1)
  return (w, bar)
}

@Test func theStripShowsTheFocusedWindowsBarAlone() throws {
  let s = barScene()
  let a = try barred(s, "a"), b = try barred(s, "b")
  s.followOwners()
  #expect(!a.bar.shows && b.bar.shows && b.bar.content == SceneRect(x: 0, y: 0, width: 1000, height: 24))
  // The focus moves: so does the strip, which is composed again.
  _ = s.takeDamage()
  _ = s.top(a.window.id)
  #expect(s.takeDamage().contains(500, 10))
  #expect(a.bar.shows && !b.bar.shows)
  // Its window hidden, the next one's is there; closed, none is.
  _ = s.hide(a.window.id)
  s.followOwners()
  #expect(!a.bar.shows && b.bar.shows)
  _ = s.close(b.window.id)
  #expect(s.window(b.bar.id) == nil)
}

@Test func aWindowHasOneBarAndOnlyWhereThereIsAStrip() throws {
  let s = barScene()
  let a = try barred(s, "a")
  #expect(s.openMenuBar(owner: a.window.id, title: "again") == nil)
  #expect(s.openMenuBar(owner: a.bar.id, title: "of a bar") == nil)
  _ = s.setMenuBar(height: 0)
  let (b, _) = s.open(title: "b", width: 300, height: 200)
  #expect(s.hearBarPlace(b.id) == BarPlace() && s.openMenuBar(owner: b.id, title: "b") == nil)
}

@Test func aProgramCannotMoveItsBar() throws {
  let s = barScene()
  let a = try barred(s, "a")
  let there = a.bar.content
  _ = s.place(a.bar.id, x: 200, y: 300)
  _ = s.move(a.bar.id, x: 200, y: 300)
  _ = s.resize(a.bar.id, width: 900, height: 700)
  _ = s.setPanel(a.bar.id, true)
  _ = s.setDesktop(a.bar.id, true)
  _ = s.setFullscreen(a.bar.id, true)
  #expect(s.setPopupArea(a.bar.id, x: 0, y: 300, width: 500, height: 400) == nil)
  s.present(a.bar.id, seq: 0, size: (500, 400), layers: [], damage: nil)
  _ = s.settleScales()
  #expect(a.bar.content == there && !a.bar.panel && !a.bar.desktop && !a.bar.fullscreen)
}

@Test func aPressInTheBarOrItsMenuKeepsTheFocus() throws {
  let s = barScene()
  let a = try barred(s, "a")
  s.followOwners()
  _ = s.moveTo(20, 10)
  #expect(s.pointerTarget()?.window == a.bar.id)
  _ = s.button(down: true)
  _ = s.button(down: false)
  let (menu, _) = try #require(s.openPopup(owner: a.bar.id, title: "File", x: 10, y: 24, width: 100, height: 200))
  #expect(menu.content == SceneRect(x: 10, y: 24, width: 100, height: 200) && s.focused == a.window.id)
  _ = s.moveTo(50, 100)
  _ = s.button(down: true)
  _ = s.button(down: false)
  #expect(s.focused == a.window.id && s.pointerTarget()?.window == menu.id && s.root(menu) === a.window)
  // Another window's focus takes the menu off the screen with the bar.
  let (b, _) = s.open(title: "b", width: 100, height: 100)
  s.followOwners()
  #expect(s.focused == b.id && !menu.shows && !a.bar.shows)
  _ = s.close(a.window.id)
  #expect(s.window(menu.id) == nil && s.window(a.bar.id) == nil)
}

@Test func nothingIsLeftUnderTheStrip() throws {
  let s = Scene(width: 1000, height: 800)
  let (desk, _) = s.open(title: "desk", width: 300, height: 200)
  _ = s.setDesktop(desk.id, true)
  let (panel, _) = s.open(title: "panel", width: 100, height: 200)
  _ = s.setPanel(panel.id, true)
  _ = s.place(panel.id, x: 900, y: 0)
  let (a, _) = s.open(title: "a", width: 300, height: 200), (z, _) = s.open(title: "z", width: 300, height: 200)
  _ = s.move(a.id, x: 40, y: a.tabHeight + a.border)
  let back = z.content
  _ = s.zoom(z.id)
  let effects = s.setMenuBar(height: 24)
  #expect(a.frame.y == 24 && z.frame.y == 24 && desk.content == SceneRect(x: 0, y: 24, width: 1000, height: 776))
  #expect(panel.content.y == 24 && effects.contains(.moved(window: panel.id, x: 900, y: 24)))
  // Nor can one be put there: placed, dragged, resized from its top.
  _ = s.place(panel.id, x: 900, y: 0)
  _ = s.place(a.id, x: 40, y: 0)
  #expect(panel.content.y == 24 && a.frame.y == 24)
  _ = s.moveTo(a.tab.x + a.tab.width / 2, a.tab.y + 10)
  _ = s.button(down: true)
  _ = s.moveTo(200, 0)
  _ = s.button(down: false)
  #expect(a.frame.y == 24)
  let (n, _) = s.open(title: "n", width: 990, height: 790)
  #expect(n.frame.y >= 24)
  // Back in the windows: the desktop and a panel at the top have the screen's top again.
  _ = s.setMenuBar(height: 0)
  #expect(desk.content == SceneRect(x: 0, y: 0, width: 1000, height: 800) && panel.content.y == 0 && z.frame.y == 0)
  _ = s.zoom(z.id)
  #expect(z.content == back)
}

@Test func aFullscreenWindowHasItsBarInIt() throws {
  let s = barScene()
  let a = try barred(s, "a")
  _ = s.setFullscreen(a.window.id, true)
  #expect(s.settleScales().contains(.barPlace(window: a.window.id, BarPlace())))
  s.followOwners()
  #expect(!a.bar.shows && s.fullscreenOnTop === a.window)
  #expect(a.window.content == SceneRect(x: 0, y: 0, width: 1000, height: 800))
  _ = s.setFullscreen(a.window.id, false)
  #expect(s.settleScales().contains(.barPlace(window: a.window.id, BarPlace(height: 24, width: 1000, screenHeight: 800))))
}

@Test func theBarIsOnTheOutputThatHoldsItsWindow() throws {
  let s = barScene([120, 240])
  _ = s.moveTo(500, 400)
  let a = try barred(s, "a")
  _ = s.move(a.window.id, x: 1200, y: 200)
  let effects = s.settleScales()
  #expect(a.bar.content == SceneRect(x: 1000, y: 0, width: 1000, height: 48) && a.bar.scale == 240)
  #expect(effects.contains(.barPlace(window: a.window.id, BarPlace(height: 24, width: 500, screenHeight: 400))))
}

@Test func theStripsGroundShowsWhereNoBarIs() throws {
  let s = barScene()
  s.decorations.menuBar = 0x123456
  s.decorations.menuBarRule = 0x654321
  func quads() -> [Quad] {
    var list = DrawList()
    s.displayList(SceneRect(x: 0, y: 0, width: 1000, height: 800), into: &list)
    return list.quads
  }
  #expect(quads().contains { $0.color == 0x123456 && $0.rect == SceneRect(x: 0, y: 0, width: 1000, height: 23) })
  #expect(quads().contains { $0.color == 0x654321 && $0.rect == SceneRect(x: 0, y: 23, width: 1000, height: 1) })
  // Not over a fullscreen window, nor where a bar is.
  let a = try barred(s, "a")
  s.followOwners()
  #expect(!quads().contains { $0.color == 0x123456 })
  _ = s.setFullscreen(a.window.id, true)
  s.followOwners()
  #expect(!quads().contains { $0.color == 0x123456 })
}
