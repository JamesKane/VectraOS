// SPDX-License-Identifier: BSD-3-Clause

// The standard commands (docs/design/hig.md): what every program calls the
// functions programs share, and their keys. A program names the one it
// has, so that a command has one label and one key in all of them, and
// neither changes with the locale or the keyboard's layout.
//
// A command's key is held with Alt. Control is for control characters,
// which a terminal passes on, and for moving by words; Super is the
// system's (chords(4)).

extension KeyPress {
  /// A command's key: `c`, by its unshifted character, with Alt.
  public static func command(_ c: Character, shift: Bool = false) -> KeyPress {
    KeyPress(.character(c.unicodeScalars.first!.value), shift: shift, alt: true)
  }
}

public enum StandardCommand: CaseIterable, Sendable {
  case new, open, save, saveAs, print, close, quit
  case undo, redo, cut, copy, paste, delete, selectAll
  case find, findAgain, findPrevious, settings

  public var label: String {
    switch self {
    case .new: "New"
    case .open: "Open"
    case .save: "Save"
    case .saveAs: "Save as…"
    case .print: "Print…"
    case .close: "Close"
    case .quit: "Quit"
    case .undo: "Undo"
    case .redo: "Redo"
    case .cut: "Cut"
    case .copy: "Copy"
    case .paste: "Paste"
    case .delete: "Delete"
    case .selectAll: "Select all"
    case .find: "Find…"
    case .findAgain: "Find again"
    case .findPrevious: "Find previous"
    case .settings: "Settings…"
    }
  }

  public var key: KeyPress {
    switch self {
    case .new: .command("n")
    case .open: .command("o")
    case .save: .command("s")
    case .saveAs: .command("s", shift: true)
    case .print: .command("p")
    case .close: .command("w")
    case .quit: .command("q")
    case .undo: .command("z")
    case .redo: .command("z", shift: true)
    case .cut: .command("x")
    case .copy: .command("c")
    case .paste: .command("v")
    case .delete: KeyPress(.delete)
    case .selectAll: .command("a")
    case .find: .command("f")
    case .findAgain: .command("g")
    case .findPrevious: .command("g", shift: true)
    case .settings: .command(",")
    }
  }
}

extension Action {
  /// A standard command under the program's own name for it ("file.save").
  /// `label` is for a command that says what it acts on ("New folder").
  public init(_ name: String, _ command: StandardCommand, label: String? = nil) {
    self.init(name, label: label ?? command.label, key: command.key)
  }
}

extension UI {
  /// Whether a menu is open: it has the arrows, Enter, Space and Escape.
  public var menuOpen: Bool { submenus.menu != 0 }

  /// Whether a key is a command's of this window: held with Alt, and bound.
  /// A window that takes its keys raw leaves these to its menus.
  public func isCommand(_ k: KeyPress) -> Bool { k.alt && bindings.contains { $0 == k } }
}
