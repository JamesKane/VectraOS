// SPDX-License-Identifier: BSD-3-Clause

// A cascaded menu is an overlay for each level (a platform shows each in a popup of its own, so the ground between two
// levels is nobody's), and its keys are Be's (BMenu::KeyDown): Up and Down move the selection, wrapping and passing the
// dimmed items; Right opens a submenu and selects its first item; Left closes the deepest; Enter and Space choose;
// Escape closes it all. The bar's Left and Right, where the menu has no use for them, move to its next menu.

import AccessTree
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import GlyphAtlas
import Testing
import TextLayout
import UICore

/// A menu of Alpha, More (a submenu: Beta one, Beta two), Gamma (dimmed) and Delta, in a UI that declares them.
struct KeyMenu {
  var u: UI
  var closed = false
  var invoked: [String] = []

  init() throws {
    u = try ui(500, 300)
    u.declare(Action("alpha", label: "Alpha"))
    u.declare(Action("beta1", label: "Beta one"))
    u.declare(Action("beta2", label: "Beta two"))
    u.declare(Action("gamma", label: "Gamma"))
    u.declare(Action("delta", label: "Delta"))
  }

  static var entries: [MenuItem] {
    [MenuItem("alpha"),
     MenuItem.submenu("More", holds: ["beta1", "beta2"]) { [MenuItem("beta1"), MenuItem("beta2")] },
     MenuItem("gamma", dimmed: true),
     MenuItem("delta")]
  }

  /// One frame with `keys`, and then the frames it asks for.
  mutating func frame(_ input: FrameInput = FrameInput(), shown: Bool = true) {
    var n = 0
    var input = input
    repeat {
      u.begin(input)
      closed = u.menu("m", shown: shown, at: (10, 10), entries: KeyMenu.entries, hasDefault: false) || closed
      for name in ["alpha", "beta1", "beta2", "gamma", "delta"] where u.take(name) != nil { invoked.append(name) }
      u.end()
      // (The same input again would be the key again: the frames it asks for have none.)
      input = FrameInput(pointerX: input.pointerX, pointerY: input.pointerY)
      n += 1
    } while u.pending && n < 5
  }

  mutating func press(_ keys: Key...) {
    for k in keys { frame(FrameInput(keys: [KeyPress(k)])) }
  }

  /// The labels of the menu rows shown.
  var labels: [String] { u.access.filter { $0.role == .menuItem }.map { $0.label } }
}

@Test func eachLevelOfACascadedMenuIsAnOverlayOfItsOwn() throws {
  var m = try KeyMenu()
  m.frame()
  #expect(m.u.overlayAreas.count == 1)
  // Resting the pointer on More opens its submenu beside it: a second overlay, and its place not the first's.
  let more = try #require(m.u.access.first { $0.label == "More" })
  m.frame(FrameInput(pointerX: more.x + 8, pointerY: more.y + 4))
  #expect(m.u.overlayAreas.count == 2)
  let (parent, child) = (m.u.overlayAreas[0], m.u.overlayAreas[1])
  #expect(child.x < parent.x + parent.width && child.x > parent.x, "beside its parent")
  // The submenu starts at its item, below the parent's top: above it, beside the parent, is nobody's, though the one
  // rectangle round both holds it.
  let gap = (x: parent.x + parent.width + 3, y: parent.y + 4)
  #expect(!parent.contains(gap.x, gap.y) && !child.contains(gap.x, gap.y))
  let all = try #require(m.u.overlayArea)
  #expect(all.contains(gap.x, gap.y), "what one popup round both levels would have shown")
  // Closed, none.
  m.frame(shown: false)
  #expect(m.u.overlayAreas.isEmpty && m.u.overlayArea == nil)
}

@Test func theArrowsMoveTheSelectionAndEnterChooses() throws {
  var m = try KeyMenu()
  m.frame()
  // Down from nothing takes the first; Down again, the submenu's item; the dimmed one is passed; and past the last it
  // wraps to the first, which Enter chooses.
  m.press(.down, .down, .down, .down, .enter)
  #expect(m.invoked == ["alpha"] && m.closed)
}

@Test func upFromNothingTakesTheLastAndSkipsTheDimmed() throws {
  var m = try KeyMenu()
  m.frame()
  m.press(.up, .enter)
  #expect(m.invoked == ["delta"], "Up from nothing is the last; and up from it, past Gamma, More")
  var n = try KeyMenu()
  n.frame()
  n.press(.up, .up, .right)
  // Delta, then Gamma passed, then More; Right opens it.
  #expect(n.labels.contains("Beta one") && n.labels.contains("Beta two"))
}

@Test func rightOpensASubmenuAndSelectsItsFirstItemLeftClosesIt() throws {
  var m = try KeyMenu()
  m.frame()
  m.press(.down, .down)
  #expect(!m.labels.contains("Beta one"), "selected, not opened")
  m.press(.right)
  #expect(m.labels.contains("Beta one") && m.u.overlayAreas.count == 2)
  // The first item of the submenu is selected: Down takes the second, Enter chooses it.
  m.press(.down, .enter)
  #expect(m.invoked == ["beta2"] && m.closed)
  // Left closes the submenu, More staying selected: Right opens it again; Enter on the first chooses it.
  var n = try KeyMenu()
  n.frame()
  n.press(.down, .down, .right)
  #expect(n.u.overlayAreas.count == 2)
  n.press(.left)
  #expect(n.u.overlayAreas.count == 1 && !n.labels.contains("Beta one") && !n.closed)
  n.press(.right, .space)
  #expect(n.invoked == ["beta1"] && n.closed, "Space chooses as Enter does")
}

@Test func enterOnASubmenuOpensItAndADimmedItemIsNotChosen() throws {
  var m = try KeyMenu()
  m.frame()
  m.press(.down, .down, .enter)
  #expect(m.labels.contains("Beta one") && !m.closed && m.invoked.isEmpty)
  m.press(.left, .down, .enter)
  // Down from More passes dimmed Gamma, to Delta.
  #expect(m.invoked == ["delta"])
}

@Test func theKeysAreTheMenusAndEscapeClosesItAll() throws {
  var m = try KeyMenu()
  m.frame()
  m.press(.down, .down, .right)
  #expect(m.u.overlayAreas.count == 2)
  m.press(.escape)
  #expect(m.closed && m.invoked.isEmpty)
}

@Test func aPointerAtRestDoesNotUndoTheKeys() throws {
  var m = try KeyMenu()
  m.frame()
  // The pointer moves onto Alpha, and stays there while the keys open More: its submenu stays open.
  let alpha = try #require(m.u.access.first { $0.label == "Alpha" })
  let at = (x: alpha.x + 8, y: alpha.y + 4)
  m.frame(FrameInput(pointerX: at.x, pointerY: at.y))
  m.frame(FrameInput(pointerX: at.x, pointerY: at.y, keys: [KeyPress(.down), KeyPress(.right)]))
  m.frame(FrameInput(pointerX: at.x, pointerY: at.y))
  m.frame(FrameInput(pointerX: at.x, pointerY: at.y))
  #expect(m.labels.contains("Beta one"))
}

@Test func aBarsMenuLeavesToItsNeighbourOnLeftAndRight() throws {
  var u = try ui(500, 300)
  for n in ["a1", "b1", "c1"] { u.declare(Action(n, label: n.uppercased())) }
  func frame(_ keys: [KeyPress] = [], pointer: (Float, Float) = (-1, -1)) {
    var input = FrameInput(pointerX: pointer.0, pointerY: pointer.1, keys: keys)
    var n = 0
    repeat {
      u.begin(input)
      u.menuBar("bar", [MenuSpec("File", ["a1"]), MenuSpec("Edit", ["b1"]), MenuSpec("View", ["c1"])])
      u.end()
      input = FrameInput(pointerX: pointer.0, pointerY: pointer.1)
      n += 1
    } while u.pending && n < 5
  }
  frame()
  // Open File by a press on its title.
  let file = try #require(u.access.first { $0.label == "File" })
  let p = (file.x + 4, file.y + 4)
  frame(pointer: p)
  u.begin(FrameInput(pointerX: p.0, pointerY: p.1, down: true, pressed: true))
  u.menuBar("bar", [MenuSpec("File", ["a1"]), MenuSpec("Edit", ["b1"]), MenuSpec("View", ["c1"])])
  u.end()
  frame(pointer: p)
  #expect(u.access.contains { $0.label == "A1" } && !u.access.contains { $0.label == "B1" })
  // Right, with nothing selected, goes to the next menu; Left comes back, and past the first wraps to the last, Help.
  frame([KeyPress(.right)], pointer: p)
  #expect(u.access.contains { $0.label == "B1" } && !u.access.contains { $0.label == "A1" })
  frame([KeyPress(.left)], pointer: p)
  #expect(u.access.contains { $0.label == "A1" })
  frame([KeyPress(.left)], pointer: p)
  #expect(u.access.contains { $0.label == "Search the menus" } && !u.access.contains { $0.label == "A1" })
}

@Test func aMenuClosesWhenItsWindowIsDeactivated() throws {
  var m = try KeyMenu()
  m.frame()
  #expect(!m.closed)
  var lost = FrameInput()
  lost.deactivated = true
  m.frame(lost)
  #expect(m.closed && m.invoked.isEmpty)
}

/// A menu's choice in force has a check mark, its label the same either way, and the rows line up whether or not they
/// are choices.
@Test func aChoiceInForceIsChecked() throws {
  var u = try ui(500, 300)
  for (name, label) in [("list", "As list"), ("icons", "As icons"), ("clean", "Clean up")] { u.declare(Action(name, label: label)) }
  var list = true
  func frame() {
    u.begin(FrameInput())
    _ = u.menu("m", shown: true, at: (10, 10), entries: [MenuItem("list", checked: list), MenuItem("icons", checked: !list),
                                                       MenuItem("clean", ruleBefore: true)], hasDefault: false)
    u.end()
  }
  frame()
  frame()
  func checked() -> [String] { u.access.filter { $0.role == .menuItem && $0.states.contains(.checked) }.map(\.label) }
  #expect(checked() == ["As list"])
  let menu = UI.key("m", in: UI.key("#root"))
  let xs = try ["list", "icons", "clean"].map { try #require(u.rect("label", in: UI.key($0, in: menu))).x }
  #expect(Set(xs).count == 1)
  let before = u.painter.list
  list = false
  frame()
  #expect(checked() == ["As icons"] && u.changed && !u.painter.list.same(as: before))
}

/// The Edit menu every window with fields has: dimmed with no field focused, and the focused field's from the menu,
/// which leaves it the focus.
@Test func theEditMenuIsTheFocusedFields() throws {
  final class Board: @unchecked Sendable { var text = "" }
  let board = Board()
  var u = try ui(500, 300)
  u.clipboard = Clipboard(read: { board.text }, write: { board.text = $0 })
  var text = "words"
  func frame(_ input: FrameInput = FrameInput()) {
    u.begin(input)
    u.menuBar("bar", [.edit()])
    u.textField("field", text: &text, width: .pixels(200))
    u.end()
  }
  func click(_ r: Rect) {
    let (x, y) = (r.x + 6, r.y + r.height / 2)
    frame(FrameInput(pointerX: x, pointerY: y))
    frame(FrameInput(pointerX: x, pointerY: y, down: true, pressed: true))
    frame(FrameInput(pointerX: x, pointerY: y, released: true))
    frame(FrameInput(pointerX: x, pointerY: y))
  }
  func item(_ label: String) throws -> Rect {
    let n = try #require(u.access.first { $0.role == .menuItem && $0.label == label })
    return Rect(x: n.x, y: n.y, width: n.width, height: n.height)
  }
  frame()
  let bar = UI.key("bar", in: UI.key("#root"))
  let title = try #require(u.rect("t0", in: bar)), field = try #require(u.rect("field", in: UI.key("#root")))
  click(title)
  #expect(u.access.filter { $0.role == .menuItem }.map(\.label) == ["Undo", "Redo", "Cut", "Copy", "Paste", "Select all"])
  #expect(u.access.filter { $0.role == .menuItem }.allSatisfy { $0.action == -1 }, "nothing to edit")
  frame(FrameInput(keys: [KeyPress(.escape)]))
  click(field)
  click(title)
  click(try item("Select all"))
  click(title)
  click(try item("Copy"))
  #expect(board.text == "words" && u.editingText)
}

/// Help, last in every bar: what is typed searches the menus, a result shows its command in its menu, selected and not
/// run, and Enter there runs it. The field that had the focus keeps it, and hears none of the typing.
@Test func helpShowsWhereACommandIs() throws {
  var u = try ui(500, 300)
  u.declare(Action("file.save", .save))
  u.declare(Action("view.list", label: "As list"))
  u.declare(Action("view.clean", label: "Clean up"))
  var text = "words", saves = 0
  func frame(_ input: FrameInput = FrameInput()) {
    u.begin(input)
    u.menuBar("bar", [MenuSpec("File", ["file.save"]), .edit(),
                      MenuSpec("View", entries: [MenuItem("view.clean", dimmed: true), .submenu("Show", holds: ["view.list"]) { [MenuItem("view.list")] }])])
    u.textField("field", text: &text, width: .pixels(200))
    if u.take("file.save") != nil { saves += 1 }
    u.end()
  }
  func key(_ k: KeyPress) {
    frame(FrameInput(keys: [k]))
    frame()
  }
  func type(_ t: String) {
    frame(FrameInput(text: t))
    frame()
  }
  func items() -> [String] { u.access.filter { $0.role == .menuItem }.map(\.label) }
  frame()
  #expect(u.access.filter { $0.role == .menu }.map(\.label) == ["File", "Edit", "View", "Help"] && u.unreachable().isEmpty)
  // Tab goes to the field, past the bar.
  key(KeyPress(.tab))
  #expect(u.editingText)
  let search = KeyPress.command("/", shift: true)
  key(search)
  type("SA")
  type("ve")
  #expect(items() == ["File → Save"] && text == "words" && u.editingText)
  if let path = ProcessInfo.processInfo.environment["VX_HELP_SAMPLE"] {
    var canvas = Canvas(width: 500, height: 300, color: 0x0A0A12)
    u.painter.render(into: &canvas)
    var ppm = Array("P6\n500 300\n255\n".utf8)
    for p in canvas.pixels { ppm += [UInt8(p >> 16 & 0xFF), UInt8(p >> 8 & 0xFF), UInt8(p & 0xFF)] }
    try Data(ppm).write(to: URL(filePath: path))
  }
  key(KeyPress(.enter))
  #expect(items() == ["Save"] && saves == 0, "shown in File")
  key(KeyPress(.enter))
  #expect(saves == 1 && !u.menuOpen)
  // Words in any order, in a submenu; Space and Backspace are the search's.
  key(search)
  #expect(items().isEmpty, "the last search is gone")
  type("list vieww")
  #expect(items() == ["No command matches"])
  key(KeyPress(.backspace))
  key(KeyPress(.space))
  #expect(items() == ["View → Show → As list"])
  key(KeyPress(.enter))
  #expect(items().contains("As list") && items().contains("Show") && u.menuOpen)
  key(KeyPress(.escape))
  // One that can't act is found, and shown, and still doesn't act.
  key(search)
  type("clean")
  key(KeyPress(.enter))
  key(KeyPress(.enter))
  #expect(items() == ["Clean up", "Show"] && u.menuOpen)
  // Alt-Escape shuts the menus and opens the first.
  key(KeyPress(.escape, alt: true))
  #expect(!u.menuOpen)
  key(KeyPress(.escape, alt: true))
  #expect(items() == ["Save"] && u.menuOpen && u.editingText)
  key(KeyPress(.enter))
  #expect(saves == 2 && text == "words")
}

/// A result pressed with the pointer shows the command too, though the pointer then rests over another menu.
@Test func aResultPressedIsShown() throws {
  var u = try ui(500, 300)
  u.declare(Action("file.save", .save))
  func frame(_ input: FrameInput) {
    u.begin(input)
    u.menuBar("bar", [MenuSpec("File", ["file.save"])])
    #expect(u.take("file.save") == nil)
    u.end()
  }
  frame(FrameInput())
  frame(FrameInput(keys: [.command("/", shift: true)]))
  frame(FrameInput(text: "save"))
  frame(FrameInput())
  let r = try #require(u.access.first { $0.role == .menuItem && $0.label == "File → Save" })
  let (x, y) = (r.x + 6, r.y + r.height / 2)
  frame(FrameInput(pointerX: x, pointerY: y))
  frame(FrameInput(pointerX: x, pointerY: y, down: true, pressed: true))
  frame(FrameInput(pointerX: x, pointerY: y, released: true))
  frame(FrameInput(pointerX: x, pointerY: y))
  frame(FrameInput(pointerX: x, pointerY: y))
  #expect(u.access.filter { $0.role == .menuItem }.map(\.label) == ["Save"])
}
