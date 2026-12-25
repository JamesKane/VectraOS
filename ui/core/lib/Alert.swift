// SPDX-License-Identifier: BSD-3-Clause

// An alert: a question or a notice over its window, which waits for the
// answer. The caller says what each answer is and the kit lays them out, so
// that every program's are in the same places: the action at the left, the
// way out at the right, and what destroys something between them, apart
// from both. Every alert has a way out, which Escape gives.
//
// It is modal to its window and to nothing else. While it is shown, what is
// built under it gets a frame with no pointer, no keys and no text
// (`begin` sets the input aside, `alert` takes it back), and an action's
// key, a script and an assistive client reach none of it. Focus starts
// nowhere: a key typed as the alert appears answers nothing, Tab goes to
// the first answer, Space presses the one with the focus, and Return does
// nothing. Focus goes back where it was when the alert goes.
//
// An alert that fits its window is drawn in it, and so is covered, moved
// and hidden as the window is. One that doesn't is given to the platform
// as an area of its own (`alertArea`).

import AccessTree

/// What an alert is about: its mark, told apart by shape as well as colour.
public enum AlertMark: UInt8, Sendable {
  /// Something to know: a disc.
  case information
  /// Something may be lost, or needs care: a diamond.
  case warning
  /// Something failed, or can't be done: an octagon.
  case stop
}

/// An alert's words and answers. An answer is a verb of one to three words
/// ("Save", "Discard changes"); "OK" is only for a notice's `out`.
public struct AlertSpec: Equatable, Sendable {
  public var mark: AlertMark
  /// What happened or what is asked, in a short sentence.
  public var message: String
  /// What it means and what can be done ("" for nothing).
  public var detail: String
  /// What the user most likely came to do, at the left.
  public var action: String?
  /// Other ways to do it, after the action.
  public var others: [String]
  /// The answer that destroys something, set apart.
  public var destructive: String?
  /// The way out, at the right, which Escape gives too: "Cancel" if it
  /// leaves everything as it was, else "Stop" or "Close".
  public var out: String

  public init(_ message: String, detail: String = "", mark: AlertMark = .warning, action: String? = nil,
              others: [String] = [], destructive: String? = nil, out: String = "Cancel")
  {
    self.message = message
    self.detail = detail
    self.mark = mark
    self.action = action
    self.others = others
    self.destructive = destructive
    self.out = out
  }
}

public enum AlertAnswer: Equatable, Sendable {
  case action
  /// One of `others`, by its place.
  case other(Int)
  case destructive
  case out
}

/// An alert's state between frames, and what it takes from one.
struct AlertState: Sendable {
  /// The alert shown last frame, and the one built in this (0: none).
  var shown: UInt64 = 0
  var built: UInt64 = 0
  /// Its boxes, in this frame's.
  var boxes: Range<Int> = 0..<0
  /// The frame's input, kept from what is under it.
  var input: FrameInput? = nil
  /// Escape came: the way out.
  var escaped = false
  /// Where the focus was before it.
  var focusBefore: UInt64 = 0
}

extension UI {
  /// Whether an alert is shown: the window's own controls get no input.
  public var alertShown: Bool { alerting.shown != 0 }

  static var alertWidth: Float { 400 }
  /// Between two answers, and on each side of the one that destroys.
  static var alertGap: Float { 8 }
  static var alertMoat: Float { 24 }

  /// An alert, built last in the frame, over everything: the answer given
  /// this frame, if one was. The caller stops building it once answered.
  /// Another message is another alert, whatever its id.
  public mutating func alert(_ id: String, _ a: AlertSpec) -> AlertAnswer? {
    if let kept = alerting.input {
      input = kept
      alerting.input = nil
    }
    let name = id + "\n" + a.message
    let key = UI.hash(parentKey, name)
    var answer: AlertAnswer? = nil
    let frameStyle = theme.style("alert")
    let sides = frameStyle.padding.left + frameStyle.padding.right

    // As wide as its answers need, or as text reads well.
    var row = buttonWidth(a.out)
    if let t = a.action { row += buttonWidth(t) + UI.alertMoat }
    for t in a.others { row += buttonWidth(t) + UI.alertGap }
    if let t = a.destructive { row += buttonWidth(t) + UI.alertMoat }
    let width = max(UI.alertWidth, row + sides)

    let first = boxes.count
    open(name, class: "alert.frame", width: .pixels(width), axis: .vertical, flags: [.background, .overlay], at: (0, 0))
    boxes[first].middle = true
    accessible(.alert, label: a.message, value: a.detail)

    let app = appName.isEmpty ? title : appName
    box("title", class: "alert.title", text: app, width: .percent(1), flags: [.background, .text])
    open("body", class: "alert", width: .percent(1), axis: .vertical)
    let markSize: Float = 32, markRoom = markSize + 14
    open("words", width: .percent(1), axis: .horizontal)
    let mark = a.mark
    custom("mark", width: .pixels(markRoom), height: .pixels(markSize)) { p, r in
      UI.drawMark(mark, &p, r.x, r.y, markSize)
    }
    open("text", width: .grow(), axis: .vertical)
    let column = width - sides - markRoom
    paragraph("message", a.message, class: "alert.message", width: column)
    if !a.detail.isEmpty {
      box("gap", width: .pixels(0), height: .pixels(6))
      paragraph("detail", a.detail, class: "alert.detail", width: column)
    }
    close()
    close()
    box("above", width: .pixels(0), height: .pixels(18))

    open("answers", width: .percent(1), axis: .horizontal)
    if let t = a.action, button("action", t) { answer = .action }
    for (n, t) in a.others.enumerated() {
      if n > 0 || a.action != nil { box("gap.\(n)", width: .pixels(UI.alertGap), height: .pixels(0)) }
      if button("other.\(n)", t) { answer = .other(n) }
    }
    if let t = a.destructive {
      // The room left is shared on both sides of it, never less than the moat.
      if a.action != nil || !a.others.isEmpty { spacer("before") }
      if button("destructive", t, class: "button.danger") { answer = .destructive }
    }
    spacer("after")
    if button("out", a.out) { answer = .out }
    close()
    close()
    close()

    if answer == nil && alerting.escaped { answer = .out }
    alerting.escaped = false
    alerting.built = key
    alerting.boxes = first..<boxes.count
    return answer
  }

  func buttonWidth(_ text: String) -> Float {
    let s = theme.style("button")
    return painter.measure(text, s) + s.padding.left + s.padding.right
  }

  /// Text broken into lines no wider than `width`, one box each.
  mutating func paragraph(_ id: String, _ text: String, class name: String, width: Float) {
    let style = theme.style(name)
    for (n, line) in wrap(text, style, width: width).enumerated() {
      box(id + ".\(n)", class: name, text: line, flags: [.text])
    }
  }

  /// `text`'s lines: broken at its newlines, and at the last space that
  /// fits; a word wider than the line is broken where it must be.
  func wrap(_ text: String, _ style: Style, width: Float) -> [String] {
    func string(_ s: ArraySlice<Unicode.Scalar>) -> String {
      var v = String.UnicodeScalarView()
      for u in s { v.append(u) }
      return String(v)
    }
    let room = width - style.padding.left - style.padding.right
    var lines: [String] = []
    let all = Array(text.unicodeScalars)
    var start = 0
    while start < all.count {
      var i = start, space = -1
      // On to the end of the first word that doesn't fit, or the line's.
      var end = all.count, next = all.count
      while i <= all.count {
        let ends = i == all.count || all[i].value == 0x0A
        if ends || all[i].value == 0x20 {
          if painter.measure(string(all[start..<i]), style) > room {
            if space >= 0 {
              (end, next) = (space, space + 1)
            } else {
              var n = i - 1
              while n > start + 1 && painter.measure(string(all[start..<n]), style) > room { n -= 1 }
              (end, next) = (max(n, start + 1), max(n, start + 1))
            }
            break
          }
          if ends {
            (end, next) = (i, i + 1)
            break
          }
          space = i
        }
        i += 1
      }
      // (An empty line keeps its height.)
      lines.append(end > start ? string(all[start..<end]) : " ")
      start = next
    }
    return lines
  }

  static func drawMark(_ mark: AlertMark, _ p: inout Painter, _ x: Float, _ y: Float, _ size: Float) {
    let color = p.theme.color(mark == .information ? "ink" : mark == .warning ? "warning" : "alert")
    var s = Style(fill: 0, ink: color)
    s.stroke = color
    s.border = 2
    func cut(_ v: Float) -> UInt32 { UIQuad.cuts(topLeft: v, topRight: v, bottomRight: v, bottomLeft: v) }
    switch mark {
    case .information: s.radius = size / 2
    case .warning: s.cuts = cut(size / 2)
    case .stop: s.cuts = cut(size * 0.29)
    }
    p.shape(x, y, size, size, s)
    var t = p.theme.style("alert.message")
    t.ink = color
    t.weight = 700
    t.textSize = 18
    let glyph = mark == .information ? "i" : "!"
    p.text(glyph, x + (size - p.measure(glyph, t)) / 2, y + (size - p.lineHeight(t)) / 2, t)
  }

  // MARK: The frame

  /// While an alert is shown, what is built under it gets a frame with
  /// nothing in it: no pointer, no keys, and its menus closed.
  mutating func setInputAside() {
    guard alerting.shown != 0 else { return }
    openMenu = 0
    openMenuBar = 0
    context = nil
    submenus = (0, [], -1)
    menuKeys.removeAll(keepingCapacity: true)
    menuStep = 0
    help = HelpSearch()
    wheelTarget = (0, 0)
    for k in input.keys where !k.control && !k.alt {
      switch k.key {
      case .tab: moveFocus(back: k.shift)
      case .space: if focus != 0 { activate = focus }
      case .escape: alerting.escaped = true
      default: break
      }
    }
    var kept = input
    (kept.keys, kept.text, kept.preedit, kept.sequence) = ([], "", "", [])
    alerting.input = kept
    input = FrameInput()
    input.time = kept.time
    input.deactivated = true
  }

  /// At the frame's end: the pointer is the alert's (or the window's again,
  /// if none was built), and the focus moves in as it opens and back as it
  /// closes.
  mutating func settleAlert() {
    if let kept = alerting.input {
      (input.pointerX, input.pointerY, input.down) = (kept.pointerX, kept.pointerY, kept.down)
      alerting.input = nil
    }
    alerting.escaped = false
    if alerting.built != 0 && alerting.shown == 0 {
      alerting.focusBefore = focus
      focus = 0
      focusVisible = false
      active = 0
      again = true
    } else if alerting.built == 0 && alerting.shown != 0 {
      focus = alerting.focusBefore
      alerting.focusBefore = 0
      again = true
    }
    alerting.shown = alerting.built
    alerting.built = 0
    if alerting.shown == 0 { alerting.boxes = 0..<0 }
  }

  /// Whether box `i` may have the pointer and the focus: any, or only the
  /// alert's while one is shown.
  func answers(_ i: Int) -> Bool { alerting.shown == 0 || alerting.boxes.contains(i) }

  /// The alert's area, in points, when it doesn't fit its window, for the
  /// platform to show over it; nil when the window shows it.
  public var alertArea: Rect? {
    guard alerting.shown != 0, alerting.boxes.lowerBound < boxes.count else { return nil }
    let r = boxes[alerting.boxes.lowerBound].rect
    if r.x >= 0 && r.y >= 0 && r.x + r.width <= width && r.y + r.height <= height { return nil }
    return r
  }
}
