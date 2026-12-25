// SPDX-License-Identifier: BSD-3-Clause

// The window menu: what can be done with any window, whatever its program
// is and whether or not it answers. Radharc draws and works it itself, with
// UICore's menu, so it looks and moves as every menu does.
//
// `Scene` says whose menu is open, and shows each level of it as a popup of
// that window (`MenuLevel`), so a renderer draws it as it does a program's
// menu. `WindowMenu` is the menu: Radharc's drawing thread has it, gives it
// the keys and the pointer, and sets its drawn levels in the scene. What is
// chosen comes out as a line of `ctl`'s words.

import Light
import TextLayout
import UICore

/// What the menu of a window says, as it was when the menu opened.
public struct WindowMenuFacts: Sendable {
  /// Which opening of a menu it is (`Scene.menuSerial`).
  public let serial: UInt64
  public let window: UInt32
  public let hideable: Bool
  public let zoomable: Bool
  public let zoomed: Bool
  /// The parts of the screen it can be tiled to, and the one it is in.
  public let parts: [ScreenPart]
  public let part: ScreenPart?
  /// Its workspace, and how many there are.
  public let workspace: Int
  public let workspaces: Int
  /// The output it opens on, and its scale, in 120ths.
  public let area: Rect
  public let scale: Int
  /// Where it opens and where the pointer is, on the desk.
  public let at: (x: Int, y: Int)
  public let pointer: (x: Int, y: Int)
  public let byKey: Bool
}

/// What the menu hears, in the desk's pixels.
public enum WindowMenuInput: Sendable {
  case move(x: Int, y: Int)
  case press, release
  case key(KeyPress)

  /// The key of an event that a menu acts on, if it is one.
  public static func key(usage: UInt16) -> WindowMenuInput? {
    let k: Key
    switch usage {
    case 0x52: k = .up
    case 0x51: k = .down
    case 0x50: k = .left
    case 0x4F: k = .right
    case 0x28, 0x58: k = .enter
    case 0x2C: k = .space
    case 0x29: k = .escape
    default: return nil
    }
    return .key(KeyPress(k))
  }
}

/// A level of the menu, drawn, and where it is on the desk.
@safe public final class MenuLevel: @unchecked Sendable {
  public let area: Rect
  let storage: UnsafeMutablePointer<UInt32>
  /// Which level it is (`Pixels.source`), given by the scene it is set in.
  var source: UInt64 = 0

  /// `area` of what `painter` holds, `area` being on an output at `origin`.
  init(_ painter: Painter, area r: Rect, origin: (x: Int, y: Int)) {
    area = Rect(x: r.x + origin.x, y: r.y + origin.y, width: r.width, height: r.height)
    let count = max(1, r.width * r.height)
    unsafe storage = UnsafeMutablePointer<UInt32>.allocate(capacity: count)
    unsafe storage.initialize(repeating: 0, count: count)
    var view = unsafe PixelView(storage, stride: r.width, x0: r.x, y0: r.y, width: r.maxX, height: r.maxY)
    view.fill(x0: r.x, y0: r.y, x1: r.maxX, y1: r.maxY, painter.theme.color("chrome") & 0xFF_FFFF)
    painter.render(into: &view, region: (r.x, r.y, r.maxX, r.maxY))
  }

  deinit { unsafe storage.deallocate() }

  var pixels: Pixels {
    var p = unsafe Pixels(unsafe: UnsafeRawPointer(storage), width: area.width, height: area.height, stride: area.width)
    p.source = source
    return p
  }

  /// Pixel `i` of it (tests).
  public func pixel(_ i: Int) -> UInt32 { unsafe storage[i] & 0xFF_FFFF }
}

public struct WindowMenu {
  public let facts: WindowMenuFacts
  /// The keys that do what an item does without the menu, by the item's line.
  let keys: [(line: String, text: String)]
  var ui: UI
  var pointer: (x: Float, y: Float)
  /// Where the pointer rests in a menu opened by a key: it lights nothing
  /// there until it moves or is pressed, so the keys start at the first item.
  var resting: (x: Float, y: Float)?
  var down = false
  /// It is open until something is chosen or it is left.
  public private(set) var isOpen = true
  /// What was chosen, a line for `ctl`.
  public private(set) var chosen: String?
  /// Something of it changed since its levels were last taken.
  var stale = true

  public init(_ facts: WindowMenuFacts, keys: [(line: String, text: String)], painter: Painter) {
    self.facts = facts
    self.keys = keys
    var painter = painter
    let s = Float(facts.scale) / Float(UIScale.one)
    painter.scale = s
    painter.list = DisplayList()
    ui = UI(painter: painter, width: Float(facts.area.width) / s, height: Float(facts.area.height) / s)
    pointer = (Float(facts.pointer.x - facts.area.x) / s, Float(facts.pointer.y - facts.area.y) / s)
    if facts.byKey {
      resting = pointer
      pointer = (-1, -1)
    }
    for (name, label) in [("hide", "Hide"), ("zoom", "Zoom"), ("back", "Send to back"), ("close", "Close")] {
      ui.declare(Action(name, label: label))
    }
    ui.declare(Action("send", label: "Move to workspace", arguments: [ActionArgument("workspace", .int)]))
    ui.declare(Action("tile", label: "Tile", arguments: [ActionArgument("part", .string)]))
    settle()
    // Opened by a key, its first item is lit for the keys to move on from.
    if facts.byKey { take(.key(KeyPress(.down))) }
  }

  /// Its painter, for whoever lent it to have its glyphs back.
  public var painter: Painter { ui.painter }

  func item(_ name: String, dimmed: Bool = false, ruleBefore: Bool = false, checked: Bool? = nil) -> MenuItem {
    var i = MenuItem(name, dimmed: dimmed, ruleBefore: ruleBefore, checked: checked)
    i.keys = key(name)
    return i
  }

  func key(_ line: String) -> String? { keys.first { same($0.line, line) }?.text }

  func entries() -> [MenuItem] {
    let (facts, keys) = (facts, keys)
    var send = MenuItem.submenu("Move to workspace", holds: ["send"]) {
      (1...max(1, facts.workspaces)).map { n in
        var i = MenuItem("send", label: String(n), arguments: [.int(Int64(n))], checked: n == facts.workspace)
        let line = "send " + String(n)
        i.keys = keys.first { same($0.line, line) }?.text
        return i
      }
    }
    send.dimmed = facts.workspace == 0 || facts.workspaces < 2
    // The Tile submenu: every part, the ones it can't have dimmed.
    var tile = MenuItem.submenu("Tile", holds: ["tile"]) {
      ScreenPart.allCases.filter { $0 != .whole }.map { part in
        var i = MenuItem("tile", label: part.label, arguments: [.string(part.rawValue)], dimmed: !facts.parts.contains(part),
                         ruleBefore: part.startsGroup, checked: facts.part == part)
        let line = "tile " + part.rawValue
        i.keys = keys.first { same($0.line, line) }?.text
        return i
      }
    }
    tile.dimmed = facts.parts.isEmpty
    return [item("hide", dimmed: !facts.hideable), item("zoom", dimmed: !facts.zoomable, checked: facts.zoomed), tile, send, item("back"),
            item("close", ruleBefore: true)]
  }

  mutating func frame(_ keys: [KeyPress] = [], pressed: Bool = false, released: Bool = false) {
    let s = Float(facts.scale) / Float(UIScale.one)
    ui.begin(FrameInput(pointerX: pointer.x, pointerY: pointer.y, down: down, pressed: pressed, released: released, keys: keys))
    let at = (Float(facts.at.x - facts.area.x) / s, Float(facts.at.y - facts.area.y) / s)
    if ui.menu("window", shown: isOpen, at: at, entries: entries(), hasDefault: false) { isOpen = false }
    for name in ["hide", "zoom", "back", "close"] where ui.take(name) != nil { chosen = name + " " + String(facts.window) }
    if let i = ui.take("send"), case .int(let n)? = i.arguments.first {
      chosen = "send " + String(n) + " " + String(facts.window)
    }
    if let i = ui.take("tile"), case .string(let part)? = i.arguments.first {
      chosen = "tile " + part + " " + String(facts.window)
    }
    ui.end()
    if ui.changed { stale = true }
  }

  /// Frames until one is as the last: a level is kept on the screen, and
  /// lit where the pointer is, from what the frame before it laid out.
  mutating func settle() {
    var n = 0
    repeat {
      frame()
      n += 1
    } while isOpen && (ui.changed || ui.pending) && n < 8
  }

  /// One thing heard.
  public mutating func take(_ input: WindowMenuInput) {
    guard isOpen else { return }
    switch input {
    case .move(let x, let y):
      resting = nil
      let s = Float(facts.scale) / Float(UIScale.one)
      pointer = (Float(x - facts.area.x) / s, Float(y - facts.area.y) / s)
      frame()
    case .press:
      if let at = resting {
        (resting, pointer) = (nil, at)
        settle()
      }
      down = true
      frame(pressed: true)
    case .release:
      down = false
      frame(released: true)
    case .key(let k): frame([k])
    }
    if isOpen { settle() }
  }

  /// Its levels drawn, the first one first; nil if they are as they were
  /// when last taken.
  public mutating func levels() -> [MenuLevel]? {
    guard stale else { return nil }
    stale = false
    let s = Float(facts.scale) / Float(UIScale.one)
    return ui.overlayAreas.map { a in
      let x = Int((a.x * s).rounded(.down)), y = Int((a.y * s).rounded(.down))
      let r = Rect(x: x, y: y, width: Int(((a.x + a.width) * s).rounded(.up)) - x, height: Int(((a.y + a.height) * s).rounded(.up)) - y)
      return MenuLevel(ui.painter, area: r, origin: (facts.area.x, facts.area.y))
    }
  }
}

extension Scene {
  /// The window whose tab or border the pointer is on, for its menu; not
  /// while a button holds a press.
  public func menuTarget() -> UInt32? {
    guard press == nil, drag == nil, let (w, part) = hit(pointer.x, pointer.y), part != .content else { return nil }
    return w.id
  }

  /// Opens window `id`'s menu, at the pointer or, by key, under its tab, in
  /// place of any that is open. nil if it has none: the desktop, a panel, a
  /// popup, a window that isn't shown, or while a question or the lock has
  /// the keys.
  public func openMenu(_ id: UInt32, byKey: Bool) -> WindowMenuFacts? {
    closeMenu()
    guard !locked, !prompts.active, let w = window(id), w.shows, !w.isView, !w.desktop, !w.panel, w.popupOf == nil else { return nil }
    press = nil
    menuOf = id
    menuSerial += 1
    menuFrom = (w.content.x, w.content.y)
    let at = byKey ? (x: w.content.x, y: w.content.y) : pointer
    let out = output(holding: Rect(x: at.x, y: at.y, width: 1, height: 1))
    return WindowMenuFacts(serial: menuSerial, window: id, hideable: true, zoomable: !w.undecorated && (w.zoomable || w.zoomed),
                           zoomed: w.zoomed && w.part == .whole,
                           parts: ScreenPart.allCases.filter { $0 != .whole && (canFill(w, $0) || w.zoomed && w.part == $0) },
                           part: w.zoomed && !w.undecorated ? w.part : nil, workspace: w.workspace, workspaces: spaces.count, area: out.area, scale: out.scale,
                           at: at, pointer: menuPointer, byKey: byKey)
  }

  /// Where the pointer is to the open menu, which goes where its window does.
  public var menuPointer: (x: Int, y: Int) {
    guard let w = window(menuOf) else { return pointer }
    return (pointer.x - (w.content.x - menuFrom.x), pointer.y - (w.content.y - menuFrom.y))
  }

  /// The open menu's levels, as drawn for opening `serial`; dropped if that
  /// menu is shut.
  public func showMenu(_ serial: UInt64, _ levels: [MenuLevel]) {
    guard menuOf != 0, serial == menuSerial, let o = window(menuOf) else { return }
    var shown = windows.filter { $0.menuLevel != nil }
    while shown.count > levels.count {
      let p = shown.removeLast()
      add(damage: p.painted)
      windows.removeAll { $0 === p }
    }
    for (n, l) in levels.enumerated() {
      menuLevelsSet += 1
      l.source = 1 << 61 | menuLevelsSet
      let p: SceneWindow
      if n < shown.count {
        p = shown[n]
        add(damage: p.painted)
      } else {
        p = SceneWindow(id: nextID, title: "", content: l.area)
        nextID += 1
        p.popupOf = menuOf
        windows.append(p)
      }
      p.scale = o.scale
      p.popupAt = (l.area.x - menuFrom.x, l.area.y - menuFrom.y)
      p.content = Rect(x: o.content.x + p.popupAt.x, y: o.content.y + p.popupAt.y, width: l.area.width, height: l.area.height)
      p.asked = (l.area.width, l.area.height)
      p.drawn = p.asked
      p.menuLevel = l
      p.images = [(1, l.pixels)]
      p.layers = [Layer(image: 1, rect: Rect(x: 0, y: 0, width: l.area.width, height: l.area.height))]
      p.presents += 1
      add(damage: p.painted)
    }
  }

  /// Shuts the menu, if one is open.
  public func closeMenu() {
    guard menuOf != 0 else { return }
    menuOf = 0
    for p in windows where p.menuLevel != nil { add(damage: p.painted) }
    windows.removeAll { $0.menuLevel != nil }
  }

  /// Window `id` beneath every other but the desktop; focus goes to the top
  /// one. nil if there's no such window; the desktop, panels, views and
  /// popups stay where they are.
  public func sendToBack(_ id: UInt32) -> [SceneEffect]? {
    guard let i = windows.firstIndex(where: { $0.id == id }) else { return nil }
    let w = windows[i]
    guard !w.desktop, !w.panel, !w.isView, w.popupOf == nil else { return [] }
    dropPress(id)
    windows.remove(at: i)
    windows.insert(w, at: (windows.lastIndex { $0.desktop } ?? -1) + 1)
    if w.shows { add(damage: w.painted) }
    return focused == id ? focus(topVisible?.id ?? 0) : []
  }
}
