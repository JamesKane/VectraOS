// SPDX-License-Identifier: BSD-3-Clause

// The Help menu, last in every menu bar, which the bar adds itself: a
// search of the window's own menus (docs/design/hig.md). A result says
// which menu the command is in and what its key is, and choosing it opens
// that menu with the command selected, so that the way there is learnt;
// it doesn't run it.
//
// What is typed goes to the search while the menu is open, without the
// keyboard's focus moving: the field that had it has it still, and the
// Edit menu's commands stay its own.

import AccessTree

/// Where a command is: a menu of the bar, the submenus opened to reach it,
/// and its place in the last.
struct MenuPlace: Equatable {
  var menu: Int
  var path: [Int] = []
  var item: Int
  /// Its action, whose key the result shows.
  var action: String
}

/// The bar's search.
struct HelpSearch {
  /// The Help menu's title while it is open, else 0.
  var open: UInt64 = 0
  var text = ""
  /// The text changed: the first result is selected.
  var changed = false
  /// A result was chosen: shown in its menu from the next frame.
  var chosen: MenuPlace?
  /// What the next menu to open has open and selected.
  var showing: MenuPlace?
}

extension UI {
  /// The most results shown: a menu is about a dozen items.
  static let mostResults = 12

  /// The keys that open the menu bar and the search, declared with the first
  /// bar.
  mutating func declareMenuKeys() {
    if actionIndex("menubar.open") == nil {
      declare(Action("menubar.open", label: "Open the menu bar", key: KeyPress(.escape, alt: true)))
    }
    if actionIndex("help.search") == nil {
      declare(Action("help.search", label: "Search the menus", key: .command("/", shift: true)))
    }
    for name in ["menubar.open", "help.search"] { if let i = actionIndex(name) { reached[i] = true } }
  }

  /// What was typed in the frame, for the search if it is open; no field
  /// hears it while a menu is.
  mutating func takeSearchText() {
    guard submenus.menu != 0 else { return }
    if help.open != 0 && help.open == openMenu && !input.text.isEmpty {
      help.text += input.text
      help.changed = true
    }
    input.text = ""
  }

  /// The Help menu's entries: the search, and under it what it found.
  func helpEntries(_ menus: [MenuSpec]) -> [MenuItem] {
    var search = MenuItem("help.search")
    search.search = help.text
    var out = [search]
    let words = help.text.utf8.split(separator: 0x20).map { $0.map(UI.folded) }
    guard !words.isEmpty else { return out }
    var found: [MenuItem] = []
    for (m, menu) in menus.enumerated() {
      find(menu.entries, words, menu.title, MenuPlace(menu: m, item: 0, action: ""), &found)
    }
    if found.isEmpty { found = [MenuItem("", label: "No command matches", dimmed: true)] }
    found[0].ruleBefore = true
    out += found.prefix(UI.mostResults)
    return out
  }

  /// The items of `entries` that have every word in their names or their
  /// menus', and those of their submenus, one level down.
  func find(_ entries: [MenuItem], _ words: [[UInt8]], _ title: String, _ place: MenuPlace, _ found: inout [MenuItem]) {
    for (n, e) in entries.enumerated() where found.count < UI.mostResults {
      let i = actionIndex(e.action)
      let name = title + " → " + (e.label ?? i.map { actions[$0].label } ?? e.action)
      if let children = e.submenu {
        guard place.path.isEmpty else { continue }
        find(children(), words, name, MenuPlace(menu: place.menu, path: [n], item: 0, action: ""), &found)
      } else if i != nil {
        let bytes = name.utf8.map(UI.folded)
        guard words.allSatisfy({ UI.holds(bytes, $0) }) else { continue }
        var item = MenuItem("", label: name)
        item.shows = MenuPlace(menu: place.menu, path: place.path, item: n, action: e.action)
        found.append(item)
      }
    }
  }

  static func folded(_ b: UInt8) -> UInt8 { b >= 0x41 && b <= 0x5A ? b + 0x20 : b }

  static func holds(_ bytes: [UInt8], _ word: [UInt8]) -> Bool {
    guard word.count <= bytes.count else { return false }
    return (0...(bytes.count - word.count)).contains { at in word.indices.allSatisfy { bytes[at + $0] == word[$0] } }
  }
}
