// SPDX-License-Identifier: BSD-3-Clause

// Menus (M6i part 6, decided 2026-10-12): Be's menu bar in each window,
// not one bar at the screen's top, and a right-click's context menu,
// whose first item routes what was clicked through the router (plumb:
// "Route → edit", board 06), the same in every app.
//
// A bar's menus hold declared actions; a menu opens on the press of its
// title (Be's), and with one open, the pointer slides across the bar to
// open the others. A menu is built closed too, so its actions are
// reachable (Actions.swift's report). The drop-down and the context menu
// are overlays: drawn over the whole frame, taking the pointer first.

import AccessTree

/// A menu of a bar: its title and its actions' names, or its entries
/// (with submenus, M6l).
public struct MenuSpec {
  public var title: String
  public var entries: [MenuItem]
  public var items: [String] { entries.map { $0.action } }
  public init(_ title: String, _ items: [String]) {
    self.title = title
    entries = items.map { MenuItem($0) }
  }
  public init(_ title: String, entries: [MenuItem]) {
    self.title = title
    self.entries = entries
  }

  /// The Edit menu of a window with text fields: the fields' own commands,
  /// in the order every program has them, then the window's.
  /// `undo` and `redo` say what the window's own Undo and Redo would take
  /// back or do again ("rename"), if there is anything.
  public static func edit(_ more: [MenuItem] = [], undo: String? = nil, redo: String? = nil) -> MenuSpec {
    var items = MenuItem.undo(undo, redo: redo)
      + ["edit.cut", "edit.copy", "edit.paste", "edit.selectAll"].map { MenuItem($0) }
    for i in items.indices { items[i].ofField = true }
    items[2].ruleBefore = true
    items[5].ruleBefore = true
    var rest = more
    if !rest.isEmpty { rest[0].ruleBefore = true }
    return MenuSpec("Edit", entries: items + rest)
  }
}

/// A menu's entry (M6l): a declared action (with the caller's label and
/// arguments, dimmed, a rule before it), and or a submenu, built only
/// while it's open; `holds` names the actions a submenu would hold, so
/// they count as reachable while it's shut.
public struct MenuItem {
  public var action: String
  public var label: String?
  public var arguments: [ActionValue]
  public var dimmed: Bool
  public var ruleBefore: Bool
  /// An icon before the label (Deskbar's apps).
  public var icon: IconRef?
  /// A choice that is on or off, or one of several: whether it is the one
  /// in force, which a check mark at the left says. Its label never
  /// changes. nil: a command.
  public var checked: Bool?
  /// The key shown for it, where the platform and not this window's bindings
  /// has one (the window menu's Super chords).
  public var keys: String?
  /// The focused text field's (Copy): dimmed while none has the focus.
  var ofField = false
  /// What it says when no field has the focus and the window has its own
  /// use for it ("Undo rename").
  var ownLabel: String?
  /// The Help menu's search, with its text; and a result of it, which shows
  /// where a command is.
  var search: String?
  var shows: MenuPlace?
  public var submenu: (() -> [MenuItem])?
  public var holds: [String]
  public init(_ action: String, label: String? = nil, arguments: [ActionValue] = [], dimmed: Bool = false,
              ruleBefore: Bool = false, icon: IconRef? = nil, checked: Bool? = nil, holds: [String] = [],
              submenu: (() -> [MenuItem])? = nil)
  {
    self.icon = icon
    self.checked = checked
    self.action = action
    self.label = label
    self.arguments = arguments
    self.dimmed = dimmed
    self.ruleBefore = ruleBefore
    self.holds = holds
    self.submenu = submenu
  }

  /// Undo and Redo of a window that has a history of its own: the focused
  /// field's while one has the focus, else the window's, naming what they
  /// would take back or do again ("Undo rename"), dimmed for nil.
  public static func undo(_ undo: String?, redo: String?) -> [MenuItem] {
    var items = [MenuItem("edit.undo"), MenuItem("edit.redo")]
    items[0].ownLabel = undo.map { "Undo " + $0 }
    items[1].ownLabel = redo.map { "Redo " + $0 }
    for i in items.indices { items[i].ofField = true }
    return items
  }

  /// A submenu with no action of its own.
  public static func submenu(_ label: String, ruleBefore: Bool = false, holds: [String] = [],
                             _ children: @escaping () -> [MenuItem]) -> MenuItem
  {
    MenuItem("", label: label, ruleBefore: ruleBefore, holds: holds, submenu: children)
  }

  /// No field has the focus: the window's own, or dimmed.
  mutating func leaveField() {
    if let ownLabel { label = ownLabel } else { dimmed = true }
  }

  /// Its id among `entries`: its action's name, by its place too when
  /// the action is several items (Deskbar's apps) or none (a submenu).
  func itemID(_ n: Int, in entries: [MenuItem]) -> String {
    if action.isEmpty { return "sub#\(n)" }
    return entries.filter { $0.action == action }.count > 1 ? action + "#\(n)" : action
  }
}

/// Where the platform shows the menu bar when it isn't in the window: at
/// the top of the screen, `width` across and `height` tall, its menus
/// opening down as far as `screenHeight`. In points.
public struct MenuBarPlace: Equatable, Sendable {
  public var width: Float
  public var height: Float
  public var screenHeight: Float
  public init(width: Float, height: Float, screenHeight: Float) {
    self.width = width
    self.height = height
    self.screenHeight = screenHeight
  }
}

extension UI {
  /// A menu bar that isn't in the window is laid out this far above it, with
  /// its menus, out of the way of anything in the window: the same frame
  /// has both, and the platform shows each where it goes. (A whole number of
  /// pixels at every scale.)
  public static let menuBarTop: Float = -16384

  /// Whether a place in the frame is the bar's, or its menus', and not the window's.
  public static func isInMenuBar(y: Float) -> Bool { y < menuBarTop / 2 }

  /// The height of a menu bar in `theme` with the line under it, in whole points.
  public static func menuBarHeight(_ theme: Theme) -> Int {
    let bar = theme.style("menubar"), title = theme.style("menubar.title")
    let h = bar.padding.top + bar.padding.bottom + title.padding.top + title.padding.bottom + title.textSize * title.lineHeight
    return Int(h.rounded(.up)) + 1
  }

  /// What bounds a menu that opens at `y`: the window and what it allows past
  /// its edges, or the screen below the menu bar.
  func menuRoom(at y: Float) -> (left: Float, top: Float, right: Float, bottom: Float) {
    if let p = menuBarPlace, UI.isInMenuBar(y: y) {
      return (0, UI.menuBarTop, p.width, UI.menuBarTop + p.screenHeight)
    }
    return (-overlayRoom.left, -overlayRoom.top, width + overlayRoom.right, height + overlayRoom.bottom)
  }

  /// Be's menu bar, across the open box (a window's content, at its top).
  /// Help, its last menu, is the bar's own (HelpMenu.swift). Its titles
  /// aren't stops of Tab's: Alt-Escape opens the first. Where the platform
  /// has a place for it outside the window (`menuBarPlace`) it takes no
  /// room here.
  public mutating func menuBar(_ id: String, _ menus: [MenuSpec]) {
    // The fields' commands, before the first field is built.
    if menus.contains(where: { $0.entries.contains { $0.ofField } }) { declareUndo() }
    if menus.contains(where: { $0.entries.contains { $0.ofField && $0.action == "edit.cut" } }) { declareEditing() }
    declareMenuKeys()
    let editing = editingText
    let own = menus, menus = own + [MenuSpec("Help", ["help.search"])]
    let place = menuBarPlace
    if let place {
      menuBarBox = boxes.count
      open(id, class: "menubar", width: .pixels(place.width), height: .pixels(place.height - 1), axis: .horizontal,
           flags: [.background, .overlay], at: (0, UI.menuBarTop))
    } else {
      open(id, class: "menubar", width: .percent(1), height: .children(), axis: .horizontal, flags: [.background])
    }
    accessible(.group, label: "Menu bar")
    let bar = boxes[boxes.count - 1].key
    // The titles first, so the menu that's open is settled before any
    // drop-down is built.
    var titles: [UInt64] = []
    for (i, m) in menus.enumerated() {
      let title = UI.hash(bar, "t\(i)")
      titles.append(title)
      let isOpen = openMenu == title
      let s = box("t\(i)", class: isOpen ? "menubar.title.open" : "menubar.title", text: m.title,
                  flags: [.clickable, .background, .text, .keepsFocus])
      accessible(.menu, label: m.title)
      if s.pressed {
        openMenu = isOpen ? 0 : title
      } else if openMenu != 0 && openMenu != title && s.hovered && !menuByKeys && openMenuBar == bar {
        openMenu = title  // sliding across the bar
      } else if s.clicked && !input.released && !isOpen {
        openMenu = title  // Space on it
      }
      if openMenu == title { openMenuBar = bar }
    }
    if take("menubar.open") != nil {
      // (With a menu open, it shuts it.)
      let shut = openMenu != 0 && openMenuBar == bar
      (openMenu, openMenuBar, selectFirstOnOpen, menuByKeys) = (shut ? 0 : titles[0], bar, !shut, true)
    }
    if take("help.search") != nil { (openMenu, openMenuBar, menuByKeys) = (titles[own.count], bar, true) }
    if let place = help.chosen, openMenuBar == bar {
      help.chosen = nil
      help.showing = place
      (openMenu, menuByKeys) = (titles[place.menu], true)
    }
    if openMenu == titles[own.count] {
      if help.open != openMenu { help = HelpSearch(open: openMenu) }
    } else if help.open == titles[own.count] {
      help.open = 0
    }
    for (i, m) in menus.enumerated() {
      let r = slot(titles[i]).map { slots[$0].rect }
      let shown = openMenu == titles[i] && r != nil
      let at = (r?.x ?? 0, (r?.y ?? 0) + (r?.height ?? 0))
      var entries = i == own.count ? (shown ? helpEntries(own) : []) : m.entries
      if !editing { for n in entries.indices where entries[n].ofField { entries[n].leaveField() } }
      if menu("m\(i)", shown: shown, at: at, entries: entries, hasDefault: false) && openMenu == titles[i] { openMenu = 0 }
    }
    // The open menu couldn't use a Left or Right: the bar's next or
    // previous menu opens, its first item selected (Be's BMenuBar).
    if menuStep != 0, let open = titles.firstIndex(of: openMenu) {
      openMenu = titles[(open + menuStep + titles.count) % titles.count]
      selectFirstOnOpen = true
      menuStep = 0
      again = true
    }
    if let place {
      box("rule", class: "menubar.rule", width: .pixels(place.width), height: .pixels(1), flags: [.background],
          at: (0, UI.menuBarTop + place.height - 1))
    }
    close()
    guard place == nil else { return }
    box(id + ".rule", class: "menubar.rule", width: .percent(1), height: .pixels(1), flags: [.background])
  }

  /// Opens context menu `id` at the pointer, about `subject` (what was
  /// right-clicked, as text the router can route).
  public mutating func openContextMenu(_ id: String, subject: String) {
    context = (UI.hash(0, id), input.pointerX, input.pointerY, subject)
  }

  /// Context menu `id`, if it's open: first an item routing its subject
  /// (`route.open`, its argument the subject: the router, M6k, takes it),
  /// labelled for where it would go ("Route → edit"), then `items`.
  /// Whether it closed this frame.
  @discardableResult
  public mutating func contextMenu(_ id: String, route destination: String? = nil, items: [String]) -> Bool {
    contextMenu(id, route: destination, entries: items.map { MenuItem($0) })
  }

  /// A context menu of entries (submenus too, M6l).
  @discardableResult
  public mutating func contextMenu(_ id: String, route destination: String? = nil, entries: [MenuItem]) -> Bool {
    if actionIndex("route.open") == nil {
      declare(Action("route.open", label: "Route", arguments: [ActionArgument("subject", .string)],
                     gesture: "a right-click's context menu"))
    }
    guard let c = context, c.key == UI.hash(0, id) else {
      _ = menu(id, shown: false, at: (0, 0), entries: entries)
      return false
    }
    let label = destination.map { "Route → " + $0 } ?? "Route"
    let closed = menu(id, shown: true, at: (c.x, c.y),
                      entries: [MenuItem("route.open", label: label, arguments: [.string(c.subject)])] + entries,
                      hasDefault: true)
    if closed { context = nil }
    return closed
  }
}
