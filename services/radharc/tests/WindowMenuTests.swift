// SPDX-License-Identifier: BSD-3-Clause

// The window menu: whose it is and when it shuts (the scene's), and what
// the pointer and the keys choose in it.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import GlyphAtlas
import OpenType
import TextLayout
import Themes
import UICore
import Testing

@testable import Radharc

typealias SceneRect = Radharc.Rect

/// The menu's levels, which have changed.
func drawn(_ m: inout WindowMenu) throws -> [MenuLevel] {
  let l = m.levels()
  return try #require(l)
}

/// A scene with a window's menu open, and the menu.
func menu(_ s: Scene, _ id: UInt32, byKey: Bool = false, keys: [(line: String, text: String)] = []) throws -> WindowMenu {
  let theme = try Theme.resolve(ThemeStack(theme: "platinum-indigo"), installed: installed)
  let painter = Painter(theme: theme, fonts: Fonts(theme: theme, from: allFonts()), cache: GlyphCache(coverageSize: 512, fieldSize: 64))
  let facts = try #require(s.openMenu(id, byKey: byKey))
  var m = WindowMenu(facts, keys: keys, painter: painter)
  s.showMenu(facts.serial, try drawn(&m))
  return m
}

/// The open menu's levels, as the scene shows them.
func levels(_ s: Scene) -> [SceneRect] { s.windows.filter { $0.popupOf != nil }.map { $0.content } }

func press(_ m: inout WindowMenu, _ x: Int, _ y: Int) {
  m.take(.move(x: x, y: y))
  m.take(.press)
  m.take(.release)
}

@Test func theRightButtonOnATabOrABorderIsForTheMenu() {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  _ = s.moveTo(w.content.x + 20, w.content.y + 20)
  #expect(s.menuTarget() == nil)
  _ = s.moveTo(w.tab.x + w.tab.width / 2, w.tab.y + 4)
  #expect(s.menuTarget() == w.id)
  _ = s.moveTo(w.content.x + 100, w.content.maxY + 2)
  #expect(s.menuTarget() == w.id)
  // Not while the left button holds it.
  _ = s.button(down: true)
  #expect(s.menuTarget() == nil)
}

@Test func theMenuShutsWithWhatItIsAbout() throws {
  let s = Scene(width: 800, height: 600)
  func opened() throws -> SceneWindow {
    let (w, _) = s.open(title: "a", width: 300, height: 200)
    _ = try menu(s, w.id)
    #expect(s.menuOf == w.id && levels(s).count == 1)
    return w
  }
  func shut() -> Bool { s.menuOf == 0 && levels(s).isEmpty }
  var w = try opened()
  _ = s.close(w.id)
  #expect(shut())
  w = try opened()
  _ = s.hide(w.id)
  #expect(shut())
  w = try opened()
  _ = s.send(w.id, to: 2)
  #expect(shut())
  w = try opened()
  _ = s.switchTo(3)
  #expect(shut())
  w = try opened()
  _ = s.resize(width: 900, height: 600)
  #expect(shut())
  w = try opened()
  s.setLocked(true, now: 0)
  #expect(shut())
  // Locked, none opens; nor on the desktop or a panel.
  #expect(s.openMenu(w.id, byKey: true) == nil)
  s.setLocked(false, now: 0)
  _ = s.setPanel(w.id, true)
  #expect(s.openMenu(w.id, byKey: true) == nil)
}

@Test func levelsDrawnForAMenuShutSinceAreDropped() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  var m = try menu(s, w.id)
  m.take(.key(KeyPress(.down)))
  let late = try drawn(&m)
  s.closeMenu()
  s.showMenu(m.facts.serial, late)
  #expect(levels(s).isEmpty)
  _ = try menu(s, w.id)
  s.showMenu(m.facts.serial, [])
  #expect(levels(s).count == 1)
}

@Test func thePointerChoosesAndAPressOutsideLeaves() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  _ = s.moveTo(w.tab.x + 30, w.tab.y + 4)
  var m = try menu(s, w.id)
  let r = levels(s)[0]
  // The first item.
  press(&m, r.x + 30, r.y + 12)
  #expect(!m.isOpen && m.chosen == "hide \(w.id)")
  m = try menu(s, w.id)
  // The last.
  press(&m, r.x + 30, r.maxY - 12)
  #expect(m.chosen == "close \(w.id)")
  m = try menu(s, w.id)
  press(&m, r.maxX + 50, r.y)
  #expect(!m.isOpen && m.chosen == nil)
}

@Test func theKeysWorkIt() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  func chosen(_ keys: Key...) throws -> String? {
    var m = try menu(s, w.id, byKey: true)
    for k in keys { m.take(.key(KeyPress(k))) }
    #expect(!m.isOpen)
    return m.chosen
  }
  // Opened by a key, the first item is selected.
  #expect(try chosen(.enter) == "hide \(w.id)")
  #expect(try chosen(.down, .enter) == "zoom \(w.id)")
  #expect(try chosen(.down, .down, .down, .right, .down, .enter) == "send 2 \(w.id)")
  #expect(try chosen(.down, .down, .right, .down, .enter) == "tile right \(w.id)")
  #expect(try chosen(.down, .down, .down, .down, .enter) == "back \(w.id)")
  #expect(try chosen(.up, .space) == "close \(w.id)")
  #expect(try chosen(.escape) == nil)
}

@Test func aPointerAtRestDoesNotLeadTheKeys() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  // Where the menu opens, over its first item.
  _ = s.moveTo(w.content.x + 40, w.content.y + 14)
  var m = try menu(s, w.id, byKey: true)
  m.take(.key(KeyPress(.enter)))
  #expect(m.chosen == "hide \(w.id)")
  // A press where it rests is on what is there.
  m = try menu(s, w.id, byKey: true)
  m.take(.press)
  m.take(.release)
  #expect(m.chosen == "hide \(w.id)")
  m = try menu(s, w.id, byKey: true)
  m.take(.key(KeyPress(.down)))
  m.take(.key(KeyPress(.enter)))
  #expect(m.chosen == "zoom \(w.id)")
}

@Test func aWindowThatDoesNotZoomHasItDimmed() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  w.limits.flags |= WindowLimits.notZoomable
  var m = try menu(s, w.id, byKey: true)
  for k in [Key.down, .right] { m.take(.key(KeyPress(k))) }
  // Down passed Zoom and Tile over, to the workspaces.
  s.showMenu(m.facts.serial, try drawn(&m))
  #expect(levels(s).count == 2)
  // Left shuts the second level.
  m.take(.key(KeyPress(.left)))
  s.showMenu(m.facts.serial, try drawn(&m))
  #expect(levels(s).count == 1)
}

@Test func theMenuStaysOnItsOutput() throws {
  let s = Scene(width: 1600, height: 600)
  let right = SceneOutput(area: Rect(x: 800, y: 0, width: 800, height: 600), scale: 180)
  _ = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 800, height: 600), scale: 120), right])
  let (w, _) = s.open(title: "a", width: 200, height: 100)
  _ = s.moveTo(1595, 597)
  _ = try menu(s, w.id)
  let r = levels(s)[0]
  #expect(r.x >= 800 && r.maxX <= 1604 && r.maxY <= 604)
}

@Test func aWindowAtTheBackIsOverTheDesktopOnly() {
  let s = Scene(width: 800, height: 600)
  let (desk, _) = s.open(title: "desk", width: 800, height: 600)
  _ = s.setDesktop(desk.id, true)
  let (bar, _) = s.open(title: "bar", width: 100, height: 20)
  _ = s.setPanel(bar.id, true)
  let (a, _) = s.open(title: "a", width: 300, height: 200)
  let (b, _) = s.open(title: "b", width: 300, height: 200)
  #expect(s.sendToBack(b.id) == [.focus(window: a.id)])
  #expect(s.windows.map { $0.id } == [desk.id, b.id, a.id, bar.id])
  #expect(s.sendToBack(desk.id) == [] && s.sendToBack(99) == nil)
  // Hidden one after another, the focus is never the panel's while a window shows.
  #expect(s.hide(a.id) == [.focus(window: b.id)])
}

/// The menu as drawn, looked at in `.build/window-menu.ppm` when
/// VX_MENU_DRAWING is set.
@Test func theMenuIsDrawnWithItsKeys() throws {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "a", width: 300, height: 200)
  _ = s.moveTo(200, 150)
  let keys = [(line: "hide", text: "Super+M"), (line: "zoom", text: "Super+Z"), (line: "back", text: "Super+B"),
              (line: "send 2", text: "Super+Shift+2"), (line: "tile left", text: "Super+Left"), (line: "tile right", text: "Super+Right")]
  let plain = try menu(s, w.id)
  let bare = levels(s)[0].width
  var m = try menu(s, w.id, byKey: true, keys: keys)
  #expect(levels(s)[0].width > bare && plain.isOpen)
  for k in [Key.down, .down, .right] { m.take(.key(KeyPress(k))) }
  s.showMenu(m.facts.serial, try drawn(&m))
  guard ProcessInfo.processInfo.environment["VX_MENU_DRAWING"] != nil else { return }
  let target = UnsafeMutablePointer<UInt32>.allocate(capacity: 800 * 600)
  defer { target.deallocate() }
  s.compose(Rect(x: 0, y: 0, width: 800, height: 600), into: target, stride: 800) { _ in InlineArray(repeating: 0) }
  var out = Data("P6\n800 600\n255\n".utf8)
  for i in 0..<(800 * 600) { out.append(contentsOf: [UInt8(target[i] >> 16 & 0xFF), UInt8(target[i] >> 8 & 0xFF), UInt8(target[i] & 0xFF)]) }
  try out.write(to: URL(filePath: "\(repository)/.build/window-menu.ppm"))
}
