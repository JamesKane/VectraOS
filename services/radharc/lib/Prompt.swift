// SPDX-License-Identifier: BSD-3-Clause

// The trusted prompt (D111, after NeoVectra's winsrv): a question one
// asker writes, which Radharc draws over every window and only the
// user's own keys and pointer answer. Pure: Main reads the devices and
// serves `prompt`; the scene draws what is here.
//
// A question is a line of rc words (`name=value`, a value with blanks or quotes in quotes, `'it''s'`, as
// factotum writes keys; its reply is the same), at most one `app=` and one `answers=`: `ask=confirm` (allow it or not) or
// `ask=key` (type a key's fields: `user?`, and `!password?`, a secret,
// drawn as bullets), `app=` the app it asks for, `answers=` the answers
// it offers besides deny (once, session, always; once if it says none),
// and what it asks about, shown as written. Questions queue, the oldest
// on screen. It waits there as a notice, with nothing to type in or press,
// and has no keys until the user goes to it (Super-Space, or a click on
// it), for it comes over whatever they are doing. The lock's question has
// them at once, and a chooser the window they work in asked for. A click
// lands only half a second after the prompt has the keys,
// as a key that answers does (so neither aimed at what was there before
// answers it); escape is deny. Tab goes through a key's fields and then
// the buttons, and space presses the button it is on; none is at first,
// and return presses none (it ends a field, going on as tab does), so a
// key typed for what was there before allows nothing. The lock's password
// is the exception: return gives it, there being nothing to choose.
//
// It is drawn in no theme's colours: a black strip, a gunmetal seal, a
// panel of its own, the rest of the screen dimmed around it.

import Kbdfs
import Light
import NdbFile
import TDUnicode

public enum PromptAnswer: Equatable, Sendable {
  case once, session, always, deny

  public var word: String {
    switch self {
    case .once: "once"
    case .session: "session"
    case .always: "always"
    case .deny: "deny"
    }
  }

  /// Its button's label.
  public var label: String {
    switch self {
    case .once: "Allow once"
    case .session: "Allow this session"
    case .always: "Always allow"
    case .deny: "Deny"
    }
  }

  init?(word: String) {
    guard let a = [PromptAnswer.once, .session, .always, .deny].first(where: { same($0.word, word) }) else {
      return nil
    }
    self = a
  }
}

/// A field of a key's question, as the user types it.
public struct PromptField: Equatable, Sendable {
  public let name: String
  public let secret: Bool
  public var value: [UInt32] = []

  public init(name: String, secret: Bool, value: [UInt32] = []) {
    self.name = name
    self.secret = secret
    self.value = value
  }
}

/// Why a question was refused.
public struct PromptRefusal: Error, Equatable {
  public let reason: String
}

public struct PromptQuestion: Equatable, Sendable {
  public enum Kind: Equatable, Sendable {
    case confirm
    case key
    case choose(save: Bool)
    /// The lock screen's (D118): a password to type, Unlock its one
    /// answer, asked only by the lock's holder.
    case unlock
    /// Radharc's own, for an encrypted volume's passphrase: what is typed is
    /// `Prompts.secret`'s, never the question's.
    case volume
  }

  public let id: UInt64
  /// The client that asked, as the launcher names it.
  public let asker: String
  /// The app it asks for (`app=`), or the asker.
  public let app: String
  public let kind: Kind
  /// What it asks about, as written.
  public let shown: String
  /// What it asks about as the prompt says it: `service=x` as the service's name, the rest as `name: value`.
  public let details: String
  /// Its buttons, left to right: the ones that allow, once first, then deny.
  public let answers: [PromptAnswer]
  public var fields: [PromptField]
  /// For a `.choose` question, the scene id of Tracker's chooser view.
  public let view: UInt32

  /// The longest `shown` taken, in bytes.
  public static let maxShown = 256
  /// The longest `app=`, in bytes (a task's name is as long), and the most fields a question may ask the user to
  /// type, and the longest a field's name: what the panel's text column and its label column hold.
  public static let maxApp = 32
  public static let maxFields = 8
  public static let maxLabel = 10

  /// Whether `name` can be an app's: not empty, at most `maxApp` bytes, no blank or control byte.
  static func isAppName(_ name: String) -> Bool {
    !name.utf8.isEmpty && name.utf8.count <= maxApp && name.utf8.allSatisfy { $0 > 0x20 && $0 != 0x7F }
  }

  /// The question in `text`, an ndb entry, asked by `asker`.
  public init(parsing text: [UInt8], id: UInt64, asker: String) throws(PromptRefusal) {
    guard let pairs = rcPairs(text) else { throw PromptRefusal(reason: "a quote is left open") }
    var kind: Kind?
    var app = asker
    var named = false, answered = false
    var offered: [PromptAnswer] = [.once]
    var shown: [String] = []
    var details: [String] = []
    var fields: [PromptField] = []
    for p in pairs {
      if same(p.attr, "ask") {
        guard kind == nil else { throw PromptRefusal(reason: "one ask= a question") }
        if same(p.value, "confirm") {
          kind = .confirm
        } else if same(p.value, "key") {
          kind = .key
        } else if same(p.value, "unlock") {
          kind = .unlock
        } else {
          throw PromptRefusal(reason: "ask= is confirm, key or unlock")
        }
      } else if same(p.attr, "app") {
        guard !named else { throw PromptRefusal(reason: "one app= a question") }
        named = true
        guard Self.isAppName(p.value) else {
          throw PromptRefusal(reason: "app= is a name of at most \(Self.maxApp) bytes, with no blank or control byte")
        }
        app = p.value
      } else if same(p.attr, "answers") {
        guard !answered else { throw PromptRefusal(reason: "one answers= a question") }
        answered = true
        offered = []
        for w in p.value.utf8.split(separator: UInt8(ascii: ",")) {
          guard let a = PromptAnswer(word: String(decoding: w, as: UTF8.self)) else {
            throw PromptRefusal(reason: "answers= are once, session and always")
          }
          if a != .deny && !offered.contains(a) { offered.append(a) }
        }
        guard !offered.isEmpty else { throw PromptRefusal(reason: "answers= offers none") }
      } else if p.attr.utf8.last == UInt8(ascii: "?") && p.value.isEmpty {
        // A field to type: `user?`, `!password?`.
        var name = Array(p.attr.utf8.dropLast())
        let secret = name.first == UInt8(ascii: "!")
        if secret { name.removeFirst() }
        guard !name.isEmpty else { throw PromptRefusal(reason: "a field without a name") }
        guard name.count <= Self.maxLabel else { throw PromptRefusal(reason: "a field's name is at most \(Self.maxLabel) bytes") }
        guard fields.count < Self.maxFields else { throw PromptRefusal(reason: "more than \(Self.maxFields) fields") }
        fields.append(PromptField(name: String(decoding: name, as: UTF8.self), secret: secret))
      } else {
        guard p.attr.utf8.first != UInt8(ascii: "!") else { throw PromptRefusal(reason: "a question holds no secret") }
        shown.append(p.value.isEmpty ? p.attr : p.attr + "=" + rcQuoted(p.value))
        details.append(p.value.isEmpty ? p.attr : same(p.attr, "service") ? p.value : p.attr + ": " + p.value)
      }
    }
    guard let kind else { throw PromptRefusal(reason: "no ask=") }
    if (kind == .key || kind == .unlock) && fields.isEmpty {
      throw PromptRefusal(reason: "a key's question has a field to type")
    }
    if kind == .confirm && !fields.isEmpty { throw PromptRefusal(reason: "a confirm has nothing to type") }
    let text = shown.joined(separator: " ")
    guard text.utf8.count <= Self.maxShown else { throw PromptRefusal(reason: "longer than \(Self.maxShown) bytes") }
    self.id = id
    self.asker = asker
    self.app = app
    self.kind = kind
    self.shown = text
    self.details = details.joined(separator: ", ")
    // Left to right: once, session, always, then deny; Unlock alone.
    answers = kind == .unlock ? [.once] : [PromptAnswer.once, .session, .always].filter { offered.contains($0) } + [.deny]
    self.fields = fields
    self.view = 0
  }

  /// A file chooser question (D111), embedding Tracker's `view`.
  public init(choosing save: Bool, id: UInt64, asker: String, app: String, types: [String], view: UInt32) {
    self.id = id
    self.asker = asker
    // The window's own word (`setApp`): what fits the first line, with nothing that can't be seen.
    let named = String(decoding: app.utf8.filter { $0 > 0x20 && $0 != 0x7F }.prefix(Self.maxApp), as: UTF8.self)
    self.app = named.isEmpty ? asker : named
    self.kind = .choose(save: save)
    let joined = types.joined(separator: ", ")
    self.shown = String(decoding: joined.utf8.prefix(Self.maxShown), as: UTF8.self)
    self.details = self.shown
    self.answers = [.once, .deny]
    self.fields = []
    self.view = view
  }

  /// Radharc's question for an encrypted volume's passphrase; `takes`: one may be typed now.
  public init(volume text: String, id: UInt64, takes: Bool) {
    self.id = id
    asker = "Encrypted disk"
    app = "Encrypted disk"
    kind = .volume
    shown = text
    details = text
    answers = takes ? [.once] : []
    fields = takes ? [PromptField(name: "passphrase", secret: true)] : []
    view = 0
  }

  /// The label on button `a` for this question.
  public func label(_ a: PromptAnswer) -> String {
    if case .choose(let save) = kind {
      if a == .once { return save ? "Save" : "Open" }
      if a == .deny { return "Cancel" }
    }
    if kind == .unlock || kind == .volume { return "Unlock" }
    return a.label
  }

  /// What its asker reads: the answer, and a key's fields with it.
  public func reply(_ answer: PromptAnswer) -> [UInt8] {
    if kind == .volume { return [] }
    var line = answer.word
    if answer != .deny {
      for f in fields {
        var value: [UInt8] = []
        for r in f.value { value += UTF8Text.encode(r) }
        line += " " + rcPair((f.secret ? "!" : "") + f.name, String(decoding: value, as: UTF8.self))
      }
    }
    return Array((line + "\n").utf8)
  }
}

/// Where a question's parts are on an output of the desk. The lengths are the prompt's at one scale, in pixels of
/// its 8 by 16 face's cells; at a larger UI scale (D203) each is a whole number of times as much (`scale`, the lengths and
/// the text), and the seal, a picture, keeps its size.
public struct PromptLayout: Equatable, Sendable {
  public static let width = 448, strip = 24, margin = 16, line = 18, fieldHeight = 22, fieldGap = 6
  public static let buttonHeight = 28, buttonGap = 8, denyGap = 24, sealRadius = 30, chooserHeight = 200
  /// The text column: right of the seal.
  public static let textX = 88

  /// The scale of an output at UI scale `s` (120ths, D203): the 8 by 16 face is a bitmap, so its pixels are a whole
  /// number of device pixels, the output's scale to the nearest whole number, halves down: 1 up to 150%, 2 up to 250%,
  /// 3 past it.
  public static func scale(ui s: Int) -> Int { min(3, max(1, (s + 59) / UIScale.one)) }

  /// The scale this layout is made at.
  public let scale: Int

  public let panel: Rect
  /// Each answer's button, left to right as the question's `answers`.
  public let buttons: [Rect]
  /// Each field's box, and where its label starts.
  public let fields: [(box: Rect, label: Int)]
  /// Where Tracker's chooser view is drawn, for a `.choose` question.
  public let chooser: Rect?
  /// The text's lines: the app, then what it asks about, wrapped.
  public let lines: [String]
  /// The question waits to be gone to: a notice at the top, of its text and `hint`, with no field and no button.
  public let waiting: Bool
  static let hint = "Super-Space or a click to answer"
  public let seal: (x: Int, y: Int)

  public static func == (a: PromptLayout, b: PromptLayout) -> Bool {
    a.panel == b.panel && a.buttons == b.buttons && a.lines == b.lines && a.chooser == b.chooser
  }

  /// On a screen of one output at 100%.
  public init(_ q: PromptQuestion, screenWidth: Int, screenHeight: Int) {
    self.init(q, area: Rect(x: 0, y: 0, width: screenWidth, height: screenHeight))
  }

  /// Centred in `area`, an output of the desk, at its UI scale `ui`; waiting, at the top of it.
  public init(_ q: PromptQuestion, area: Rect, ui: Int = UIScale.one, waiting: Bool = false) {
    self.waiting = waiting
    let (screenWidth, screenHeight) = (area.width, area.height)
    let k = Self.scale(ui: ui)
    scale = k
    let (strip, margin, line, fieldHeight, fieldGap) = (Self.strip * k, Self.margin * k, Self.line * k, Self.fieldHeight * k,
                                                     Self.fieldGap * k)
    let (buttonHeight, buttonGap, textX, chooserHeight) = (Self.buttonHeight * k, Self.buttonGap * k, Self.textX * k,
                                                          Self.chooserHeight * k)
    // A button is as wide as its label and 12 cells' worth of room; the panel as wide as its buttons need.
    let widths = q.answers.map { max(72 * k, q.label($0).utf8.count * 8 * k + 24 * k) }
    let row = widths.reduce(0, +) + max(0, widths.count - 2) * buttonGap + (widths.count > 1 ? Self.denyGap * k : 0)
    let wide = max(Self.width * k, row + 2 * margin)
    let columns = ((waiting ? Self.width * k : wide) - textX - margin) / (8 * k)
    // Who asks, as the launcher names it, on a line of its own where it isn't the app: the app's name is the
    // asker's text, and never pushes it out of sight.
    var lines = [q.app]
    if !same(q.app, q.asker) { lines.append("from " + q.asker) }
    let askText: String
    switch q.kind {
    case .confirm: askText = "wants to use " + q.details
    case .key: askText = "needs a key: " + q.details
    case .unlock: askText = "The screen is locked. Type the password of " + q.details
    case .volume: askText = q.details
    case .choose(let save):
      askText = (save ? "wants to save a file" : "wants to open a file") + (q.details.isEmpty ? "" : " (" + q.details + ")")
    }
    lines += Self.wrap(askText, columns, at: 5)
    let shownFields = waiting ? [] : q.fields
    let text = lines.count * line + (waiting ? fieldGap + line : shownFields.count * (fieldHeight + fieldGap))
    let header = max(2 * Self.sealRadius + 8 * k, text)
    let hasChooser: Bool
    if case .choose = q.kind, !waiting { hasChooser = true } else { hasChooser = false }
    let body = hasChooser ? header + 8 * k + chooserHeight : header
    let height = strip + 12 * k + body + (waiting ? 0 : 12 * k + buttonHeight) + margin
    let w = min(waiting ? Self.width * k : wide, screenWidth), h = min(height, screenHeight)
    let p = Rect(x: area.x + (screenWidth - w) / 2, y: area.y + (waiting ? min(margin, screenHeight - h) : (screenHeight - h) / 2),
                 width: w, height: h)
    panel = p
    self.lines = lines
    seal = (p.x + 44 * k, p.y + strip + 12 * k + Self.sealRadius + 4 * k)
    var y = p.y + strip + 12 * k + lines.count * line + fieldGap
    var fields: [(box: Rect, label: Int)] = []
    for _ in shownFields {
      fields.append((Rect(x: p.x + textX + 88 * k, y: y, width: p.width - textX - 88 * k - margin, height: fieldHeight),
                     p.x + textX))
      y += fieldHeight + fieldGap
    }
    self.fields = fields
    if hasChooser {
      chooser = Rect(x: p.x + margin, y: p.y + strip + 12 * k + header + 8 * k, width: max(1, p.width - 2 * margin),
                     height: chooserHeight)
    } else {
      chooser = nil
    }
    // The ones that allow from the left, deny at the right, apart from them.
    var x = p.x + margin
    var buttons: [Rect] = []
    for (i, bw) in widths.enumerated() where !waiting {
      let atRight = i > 0 && i == widths.count - 1
      buttons.append(Rect(x: atRight ? p.maxX - margin - bw : x, y: p.maxY - margin - buttonHeight, width: bw,
                          height: buttonHeight))
      x += bw + buttonGap
    }
    self.buttons = buttons
  }

  /// `text` in lines of `columns`, broken at spaces where it can be, at
  /// most `limit` of them, the last ending in an ellipsis if cut.
  static func wrap(_ text: String, _ columns: Int, at limit: Int) -> [String] {
    var out: [String] = []
    var rest = Array(text.unicodeScalars)
    while !rest.isEmpty {
      if out.count == limit - 1 && rest.count > columns {
        var s = String.UnicodeScalarView()
        s.append(contentsOf: rest[..<(columns - 1)])
        s.append(Unicode.Scalar(0x2026)!)
        out.append(String(s))
        break
      }
      var n = min(columns, rest.count)
      if n < rest.count, let space = rest[..<n].lastIndex(of: " "), space > 0 { n = space }
      var s = String.UnicodeScalarView()
      s.append(contentsOf: rest[..<n])
      out.append(String(s))
      rest.removeFirst(n)
      while rest.first == " " { rest.removeFirst() }
    }
    return out
  }
}

/// The questions asked, the oldest on screen, and the user working it.
public struct Prompts: Sendable {
  /// How long a question is on screen before a click or a key answers it.
  public static let arming: Int64 = 500_000_000

  public private(set) var queue: [PromptQuestion] = []
  /// Whether the prompt has the user's keys and pointer: they went to the question on screen, or it is one that has them at once.
  public private(set) var active = false
  /// When it was given them.
  public private(set) var since: Int64 = 0
  /// The button pressed and not yet let go.
  public private(set) var pressed: Int?
  /// Where Tab is: a field, typed into, or past them the button space presses; -1, nowhere (a question with
  /// nothing to type, as it shows).
  public private(set) var field = 0
  /// Clicks and keys that came before the question was armed.
  public private(set) var ignored = 0
  var nextID: UInt64 = 1

  public init() {}

  /// The volume's passphrase, as it is typed.
  public let secret = SecretText()

  /// The screen is locked (D118): only an unlock question shows, or the volume's.
  public var locked = false

  public var showing: PromptQuestion? {
    guard let q = queue.first else { return nil }
    return !locked || q.kind == .unlock || q.kind == .volume ? q : nil
  }

  /// The one on screen, if the prompt has the keys.
  public var answering: PromptQuestion? { active ? showing : nil }

  /// The user goes to the question on screen; true if it was waiting.
  public mutating func go(now: Int64) -> Bool {
    guard !active, showing != nil else { return false }
    shown(now, active: true)
    return true
  }

  /// And leaves it to wait again, what was typed gone; not the lock's or the volume's.
  public mutating func leave(now: Int64) -> Bool {
    guard let q = answering, q.kind != .unlock, q.kind != .volume else { return false }
    shown(now)
    return true
  }

  public mutating func newID() -> UInt64 {
    defer { nextID += 1 }
    return nextID
  }

  /// Queues `q`; true if it is now on screen, with the keys at once if `active`.
  /// The volume's question goes before every other, then an unlock question.
  public mutating func ask(_ q: PromptQuestion, now: Int64, active: Bool = false) -> Bool {
    if q.kind == .volume {
      secret.wipe()
      queue.insert(q, at: 0)
    } else if q.kind == .unlock {
      let after = queue.first?.kind == .volume ? 1 : 0
      queue.insert(q, at: after)
      guard after == 0 else { return false }
    } else {
      queue.append(q)
      guard queue.count == 1 else { return false }
    }
    shown(now, active: active)
    return true
  }

  /// The screen was locked or unlocked: what shows may change.
  public mutating func setLocked(_ on: Bool, now: Int64) {
    guard locked != on else { return }
    locked = on
    shown(now)
  }

  /// The secure attention key, locked: the field emptied.
  public mutating func clearFields() -> Outcome {
    guard var q = showing, q.kind == .unlock || q.kind == .volume else { return .none }
    if q.kind == .volume { secret.wipe() }
    for i in q.fields.indices { q.fields[i].value = [] }
    queue[0] = q
    field = 0
    return .redraw
  }

  /// Takes question `id` away, answered or not; true if the one on screen
  /// changed.
  public mutating func withdraw(_ id: UInt64, now: Int64) -> Bool {
    guard let i = queue.firstIndex(where: { $0.id == id }) else { return false }
    queue.remove(at: i)
    guard i == 0 else { return false }
    shown(now)
    return true
  }

  /// A question shows, or the one there waits or has the keys from now. One that waits holds nothing typed.
  mutating func shown(_ now: Int64, active on: Bool = false) {
    active = showing.map { on || $0.kind == .unlock || $0.kind == .volume } ?? false
    if !active, !queue.isEmpty {
      for i in queue[0].fields.indices { queue[0].fields[i].value = [] }
    }
    since = now
    pressed = nil
    field = showing?.fields.isEmpty == false ? 0 : -1
  }

  func armed(_ now: Int64) -> Bool { now - since >= Self.arming }

  /// What the user did came to this.
  public enum Outcome: Equatable, Sendable {
    /// Nothing that shows.
    case none
    /// The prompt looks different.
    case redraw
    /// Question `id` is answered: its asker reads `reply`.
    case answered(id: UInt64, reply: [UInt8])
  }

  /// The pointer's button went down at (x, y).
  public mutating func press(_ x: Int, _ y: Int, now: Int64, _ layout: PromptLayout) -> Outcome {
    guard answering != nil else { return .none }
    guard armed(now) else {
      ignored += 1
      return .none
    }
    if let i = layout.buttons.firstIndex(where: { $0.contains(x, y) }) {
      pressed = i
      return .redraw
    }
    if let i = layout.fields.firstIndex(where: { $0.box.contains(x, y) }), i != field {
      field = i
      return .redraw
    }
    return .none
  }

  /// It came up at (x, y): over the button it went down on, that answer.
  public mutating func release(_ x: Int, _ y: Int, _ layout: PromptLayout) -> Outcome {
    guard let q = answering, let i = pressed else { return .none }
    pressed = nil
    guard layout.buttons[i].contains(x, y), q.kind != .volume || secret.count > 0 else { return .redraw }
    return .answered(id: q.id, reply: q.reply(q.answers[i]))
  }

  /// A rune typed (kbdfs's `c`): escape denies; tab goes on to the next
  /// field or button; on a button, space presses it; in a field, its text
  /// and backspace, and return goes on as tab does, but gives the lock its
  /// password. A chooser's keys are its view's, but for escape.
  public mutating func typed(_ rune: UInt32, now: Int64) -> Outcome {
    guard var q = answering else { return .none }
    if q.kind == .volume { return typedSecret(rune, now: now, &q) }
    // (Escape clears an unlock's field: there is nothing to deny.)
    if rune == 0x1B && q.kind == .unlock { return clearFields() }
    let ends = rune == 0x0A || rune == 0x0D
    let inField = q.fields.indices.contains(field)
    let button = field - q.fields.count
    var answer: PromptAnswer?
    if rune == 0x1B {
      answer = .deny
    } else if case .choose = q.kind {
      return .none
    } else if ends && inField && q.kind == .unlock {
      answer = .once
    } else if rune == 0x20 && q.answers.indices.contains(button) {
      answer = q.answers[button]
    }
    if let answer {
      guard armed(now) else {
        ignored += 1
        return .none
      }
      return .answered(id: q.id, reply: q.reply(answer))
    }
    if rune == 0x09 || ends && inField {
      field = (field + 1) % (q.fields.count + q.answers.count)
      return .redraw
    }
    guard inField else { return .none }
    switch rune {
    case 0x08, 0x7F:
      guard !q.fields[field].value.isEmpty else { return .none }
      q.fields[field].value.removeLast()
    default:
      guard rune >= 0x20, q.fields[field].value.count < 128 else { return .none }
      q.fields[field].value.append(rune)
    }
    queue[0] = q
    return .redraw
  }
}

extension Prompts {
  /// A rune of the volume's passphrase: the question has only how many
  /// marks to draw.
  mutating func typedSecret(_ rune: UInt32, now: Int64, _ q: inout PromptQuestion) -> Outcome {
    guard !q.fields.isEmpty else { return .none }  // one is being checked
    switch rune {
    case 0x1B: return clearFields()
    case 0x0A, 0x0D:
      guard armed(now) else {
        ignored += 1
        return .none
      }
      return secret.count > 0 ? .answered(id: q.id, reply: []) : .none
    case 0x08, 0x7F: guard secret.removeLast() else { return .none }
    default: guard rune >= 0x20, secret.append(rune) else { return .none }
    }
    q.fields[0].value = [UInt32](repeating: 0x2022, count: secret.count)
    queue[0] = q
    return .redraw
  }
}

/// The prompt's own colours: no theme's.
enum Trusted {
  static let edge: UInt32 = 0x00_0000, face: UInt32 = 0xC8_CCD0, light: UInt32 = 0xF4_F6F8, shade: UInt32 = 0x70_767E
  static let ink: UInt32 = 0x16_1616, dim: UInt32 = 0x4A_5058, strip: UInt32 = 0x00_0000, stripLine: UInt32 = 0x3C_3C3C
  static let heading: UInt32 = 0xFF_FFFF, well: UInt32 = 0xFF_FFFF
  /// What the screen beneath is dimmed to: a quarter of its light.
  static let dimming: [UInt8] = (0..<256).map { UInt8(Light.encode(Light.decode(UInt32($0)) / 4)) }

  /// The seal's pixel at (dx, dy) from its centre, if it has one: a
  /// gunmetal disc lit from the top left, in a dark ring with teeth.
  static func seal(_ dx: Int, _ dy: Int) -> UInt32? {
    let r2 = dx * dx + dy * dy
    guard r2 <= 30 * 30 else { return nil }
    let tooth = dx * dy == 0 || dx == dy || dx == -dy || 2 * dx == dy || dx == 2 * dy || 2 * dx == -dy || dx == -2 * dy
    if r2 > 27 * 27 { return tooth || r2 <= 28 * 28 ? 0x2A_2E33 : nil }
    if r2 > 24 * 24 { return 0x3A_3F44 }
    var lit = min(0x90, max(0x40, 0x68 - (dx + dy) * 2))
    if r2 < 9 * 9 { lit -= 0x14 }
    return UInt32(lit) << 16 | UInt32(lit + 6) << 8 | UInt32(lit + 12)
  }
}


extension PromptLayout {
  /// What drawing `q` adds to `list` within `clip`, over a screen it dims
  /// first; `pressed` and `field` as `Prompts` keeps them.
  func draw(_ q: PromptQuestion, pressed: Int?, field: Int, screen: Rect, clip r: Rect, into list: inout DrawList) {
    let k = scale
    func fill(_ rect: Rect, _ color: UInt32) {
      let c = rect.intersection(r)
      if !c.isEmpty { list.quads.append(Quad(c, kind: Quad.fill, color: color)) }
    }
    /// A line of the 8 by 16 face, each pixel `k` square: as the face's glyphs at the first scale, and past it a
    /// fill for each run of set pixels in a row of a glyph, so that nothing but the face's own bitmaps is drawn.
    func text(_ s: String, _ x: Int, _ y: Int, _ color: UInt32, until end: Int) {
      var tx = x
      for scalar in s.unicodeScalars where tx + 8 * k <= end {
        let cell = Rect(x: tx, y: y, width: 8 * k, height: 16 * k)
        if cell.intersection(r).isEmpty {
          tx += 8 * k
          continue
        }
        if k == 1 {
          let c = cell.intersection(r)
          list.quads.append(Quad(c, sx: c.x - cell.x, sy: c.y - cell.y, texture: scalar.value, kind: Quad.glyph, color: color))
        } else if let rows = unsafe Scene.glyphRows?(scalar.value) {
          for row in 0..<16 {
            let bits = rows[row]
            var col = 0
            while col < 8 {
              guard bits & (0x80 >> UInt8(col)) != 0 else {
                col += 1
                continue
              }
              var run = 1
              while col + run < 8 && bits & (0x80 >> UInt8(col + run)) != 0 { run += 1 }
              fill(Rect(x: tx + col * k, y: y + row * k, width: run * k, height: k), color)
              col += run
            }
          }
        }
        tx += 8 * k
      }
    }
    func bevel(_ b: Rect, sunk: Bool) {
      fill(b, Trusted.edge)
      fill(Rect(x: b.x + k, y: b.y + k, width: b.width - 2 * k, height: b.height - 2 * k), sunk ? Trusted.light : Trusted.shade)
      fill(Rect(x: b.x + k, y: b.y + k, width: b.width - 3 * k, height: b.height - 3 * k), sunk ? Trusted.shade : Trusted.light)
      fill(Rect(x: b.x + 2 * k, y: b.y + 2 * k, width: b.width - 4 * k, height: b.height - 4 * k), Trusted.face)
    }
    // The screen beneath, dimmed but for the panel; locked, black. Dimmed says that the prompt has the keys.
    let s = screen.intersection(r)
    if !s.isEmpty && !waiting { list.quads.append(q.kind == .unlock || q.kind == .volume ? Quad(s, kind: Quad.fill, color: 0) : Quad(s, kind: Quad.dim)) }
    let p = panel
    bevel(p, sunk: false)
    // The strip: black, its heading in white.
    let strip = Self.strip * k, margin = Self.margin * k
    fill(Rect(x: p.x + k, y: p.y + k, width: p.width - 2 * k, height: strip - k), Trusted.strip)
    fill(Rect(x: p.x + k, y: p.y + k, width: p.width - 2 * k, height: k), Trusted.stripLine)
    let heading: String = switch q.kind {
    case .confirm: "Approval"
    case .key: "Key"
    case .choose(let save): save ? "Save file" : "Open file"
    case .unlock, .volume: "Locked"
    }
    text(heading, p.x + 12 * k, p.y + 4 * k, Trusted.heading, until: p.maxX - 12 * k)
    // The seal.
    let sr = Self.sealRadius
    let sealBox = Rect(x: seal.x - sr, y: seal.y - sr, width: 2 * sr + 1, height: 2 * sr + 1).intersection(r)
    if !sealBox.isEmpty {
      list.quads.append(Quad(sealBox, sx: sealBox.x - seal.x, sy: sealBox.y - seal.y, kind: Quad.seal))
    }
    // The app, then what it asks.
    let end = p.maxX - margin
    for (i, line) in lines.enumerated() {
      text(line, p.x + Self.textX * k, p.y + strip + 12 * k + i * Self.line * k, i == 0 ? Trusted.ink : Trusted.dim, until: end)
    }
    if waiting {
      text(Self.hint, p.x + Self.textX * k, p.y + strip + 12 * k + lines.count * Self.line * k + Self.fieldGap * k, Trusted.ink, until: end)
    }
    // The fields: a label, a well, the text (a secret's as bullets).
    for (i, f) in fields.enumerated() where i < q.fields.count {
      let qf = q.fields[i]
      text(qf.name, f.label, f.box.y + 3 * k, Trusted.ink, until: f.box.x - 8 * k)
      fill(f.box, i == field ? Trusted.edge : Trusted.shade)
      fill(Rect(x: f.box.x + k, y: f.box.y + k, width: f.box.width - 2 * k, height: f.box.height - 2 * k), Trusted.well)
      var shown = String.UnicodeScalarView()
      for r in qf.value { shown.append(qf.secret ? Unicode.Scalar(0x2022)! : Unicode.Scalar(r) ?? "?") }
      // The end of a long one shows.
      let room = max(0, (f.box.width - 8 * k) / (8 * k) - 1)
      let tail = String(String.UnicodeScalarView(shown.suffix(room)))
      text(tail, f.box.x + 4 * k, f.box.y + 3 * k, Trusted.ink, until: f.box.maxX - 4 * k)
      if i == field {
        fill(Rect(x: f.box.x + 4 * k + tail.unicodeScalars.count * 8 * k, y: f.box.y + 3 * k, width: 2 * k, height: 16 * k),
             Trusted.ink)
      }
    }
    if let c = chooser {
      fill(Rect(x: c.x - k, y: c.y - k, width: c.width + 2 * k, height: c.height + 2 * k), Trusted.edge)
      fill(c, Trusted.well)
    }
    // The buttons; the one Tab is on, which space presses, in a ring of its own.
    for (i, b) in buttons.enumerated() where i < q.answers.count {
      if i == field - q.fields.count { fill(Rect(x: b.x - 2 * k, y: b.y - 2 * k, width: b.width + 4 * k, height: b.height + 4 * k), Trusted.edge) }
      bevel(b, sunk: pressed == i)
      let label = q.label(q.answers[i])
      let shift = pressed == i ? k : 0
      text(label, b.x + (b.width - label.utf8.count * 8 * k) / 2 + shift, b.y + (b.height - 16 * k) / 2 + shift,
           Trusted.ink, until: b.maxX - 2 * k)
    }
  }
}
