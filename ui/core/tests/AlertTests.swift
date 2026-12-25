// SPDX-License-Identifier: BSD-3-Clause

// The alert (uicore(2)): its answers' places whatever they are, Return
// answering nothing, Escape the way out, Space the focused answer; the
// window under it given no input, and its focus given back; its area when
// it doesn't fit; its words broken into lines.

import AccessTree
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import GlyphAtlas
import Testing
import TextLayout
import UICore

private let changes = AlertSpec("Save the changes to Letter?", detail: "They are lost if you don't.", action: "Save",
                                destructive: "Discard changes")

/// A window with a field and a button under an alert.
private struct Asked {
  var u: UI
  var spec: AlertSpec?
  var answers: [AlertAnswer] = []
  var text = ""
  var counted = 0
  var saved = 0

  init(_ spec: AlertSpec?, width: Float = 600, height: Float = 400) throws {
    u = try ui(width, height)
    u.appName = "Edit"
    u.declare(Action("file.save", label: "Save it", key: KeyPress(.character(0x73), control: true)))
    self.spec = spec
  }

  mutating func frame(_ input: FrameInput = FrameInput()) {
    u.begin(input)
    u.textField("field", text: &text, label: "Text", width: .pixels(200))
    if u.button("count", "Count") { counted += 1 }
    if u.take("file.save") != nil { saved += 1 }
    if let s = spec, let a = u.alert("alert", s) {
      answers.append(a)
      spec = nil
    }
    u.end()
  }

  mutating func press(_ keys: Key...) { frame(FrameInput(keys: keys.map { KeyPress($0) })) }

  func node(_ label: String) throws -> AccessNode { try #require(u.access.first { $0.label == label }) }

  mutating func click(_ label: String) throws {
    let n = try node(label)
    let (x, y) = (n.x + n.width / 2, n.y + n.height / 2)
    frame(FrameInput(pointerX: x, pointerY: y))
    frame(FrameInput(pointerX: x, pointerY: y, down: true, pressed: true))
    frame(FrameInput(pointerX: x, pointerY: y, released: true))
  }
}

@Test func theActionIsAtTheLeftAndTheWayOutAtTheRight() throws {
  var w = try Asked(AlertSpec("Save?", action: "Save", others: ["Save as"], destructive: "Discard changes"))
  w.frame()
  let (save, other) = (try w.node("Save"), try w.node("Save as"))
  let (discard, cancel) = (try w.node("Discard changes"), try w.node("Cancel"))
  let alert = try #require(w.u.access.first { $0.role == .alert })
  #expect(alert.label == "Save?" && w.u.access.contains { $0.label == "Edit" }, "titled with the program's name")
  #expect(save.x + save.width < other.x && other.x < discard.x && discard.x < cancel.x)
  // The one that destroys is apart from both.
  #expect(discard.x - (other.x + other.width) >= 23.9 && cancel.x - (discard.x + discard.width) >= 23.9)
  #expect(save.x >= alert.x && cancel.x + cancel.width <= alert.x + alert.width)
  // Whatever answers it has, the way out is in the same place.
  for s in [AlertSpec("a", action: "Go"), AlertSpec("b", destructive: "Delete"), AlertSpec("c", out: "Close")] {
    var v = try Asked(s)
    v.frame()
    let out = try v.node(s.out)
    #expect(abs(out.x + out.width - (cancel.x + cancel.width)) < 0.01 || alert.width != v.u.access.first { $0.role == .alert }?.width)
    if let d = s.destructive { #expect(out.x - (try v.node(d).x + v.node(d).width) >= 23.9) }
  }
}

@Test func returnAnswersNothingAndEscapeIsTheWayOut() throws {
  var w = try Asked(changes)
  w.frame()
  // As it comes, nothing has the focus: neither key answers.
  w.press(.enter)
  w.press(.space)
  #expect(w.answers.isEmpty)
  w.press(.tab)
  w.press(.enter)
  #expect(w.answers.isEmpty && w.spec != nil, "Return on the focused answer")
  w.press(.escape)
  #expect(w.answers == [.out])
}

@Test func tabGoesRoundTheAnswersAndSpacePresses() throws {
  for (tabs, want) in [(1, AlertAnswer.action), (2, .destructive), (3, .out), (4, .action)] {
    var w = try Asked(changes)
    w.frame()
    for _ in 0..<tabs { w.press(.tab) }
    w.press(.space)
    #expect(w.answers == [want], "\(tabs)")
  }
}

@Test func aClickAnswers() throws {
  for (label, want) in [("Save", AlertAnswer.action), ("Discard changes", .destructive), ("Cancel", .out)] {
    var w = try Asked(changes)
    w.frame()
    try w.click(label)
    #expect(w.answers == [want], "\(label)")
  }
}

@Test func theWindowUnderItGetsNoInput() throws {
  var w = try Asked(nil)
  w.frame()
  w.press(.tab)
  w.frame(FrameInput(text: "a"))
  let field = w.u.focus
  #expect(w.text == "a" && field != 0)
  w.spec = changes
  w.frame()
  #expect(w.u.alertShown && w.u.focus == 0)
  // Typing, an action's key, a click on a control beside the alert, a
  // script and an assistive client.
  w.frame(FrameInput(keys: [KeyPress(.character(0x73), control: true)], text: "b"))
  try w.click("Count")
  #expect(throws: PerformError.alert) { try w.u.perform("file.save") }
  let count = try w.node("Count").key
  #expect(throws: PerformError.alert) { try w.u.press(count) }
  w.frame()
  #expect(w.text == "a" && w.saved == 0 && w.counted == 0 && w.spec != nil)
  // A program that takes the focus for its text takes it once the alert goes.
  w.u.focus(on: field)
  #expect(w.u.focus == 0)
  let out = try w.node("Cancel").key
  try w.u.press(out)
  w.frame()
  #expect(w.answers == [.out])
  w.frame()
  #expect(!w.u.alertShown && w.u.focus == field, "the focus is back")
  w.frame(FrameInput(text: "c"))
  #expect(w.text == "ac")
}

@Test func aSecondAlertStartsWithNoFocus() throws {
  var w = try Asked(changes)
  w.frame()
  w.press(.tab)
  #expect(w.u.focus != 0)
  w.spec = AlertSpec("Another", action: "Save")
  w.frame()
  #expect(w.u.alertShown && w.u.focus == 0)
  w.press(.space)
  #expect(w.answers.isEmpty)
}

@Test func anAlertClosesAnOpenMenu() throws {
  var u = try ui(600, 400)
  u.declare(Action("a", label: "Alpha"))
  func frame(_ input: FrameInput = FrameInput(), alert: Bool = false) {
    u.begin(input)
    u.menuBar("bar", [MenuSpec("File", ["a"])])
    if alert { _ = u.alert("alert", changes) }
    u.end()
  }
  frame()
  frame(FrameInput(keys: [KeyPress(.tab)]))
  frame(FrameInput(keys: [KeyPress(.space)]))
  frame()
  #expect(u.overlayAreas.count == 1)
  frame(alert: true)
  frame(alert: true)
  #expect(u.overlayAreas.isEmpty && u.alertArea == nil)
}

@Test func anAlertTooBigForItsWindowHasAnAreaOfItsOwn() throws {
  var w = try Asked(changes, width: 200, height: 80)
  w.frame()
  let r = try #require(w.u.alertArea)
  #expect(r.x < 0 && r.y == 0 && r.width >= 400 && w.u.overlayAreas.isEmpty)
  var fits = try Asked(changes)
  fits.frame()
  #expect(fits.u.alertArea == nil && fits.u.overlayAreas.isEmpty)
}

@Test func itsWordsAreBrokenIntoLines() throws {
  let long = "The volume has no room left for this file, so nothing of it was written. Delete something or choose another volume."
  var w = try Asked(AlertSpec("Full", detail: long + "\n\nSecond " + String(repeating: "W", count: 80)))
  w.frame()
  let alert = try #require(w.u.access.first { $0.role == .alert })
  let lines = w.u.access.filter { $0.role == .label && $0.y > alert.y + 40 }
  #expect(lines.count >= 6)
  for l in lines { #expect(l.x >= alert.x && l.x + l.width <= alert.x + alert.width, "\(l.label)") }
  let words = lines.map { $0.label }.joined(separator: " ")
  #expect(words.contains(long), "no word is lost: \(words)")
  #expect(words.filter { $0 == "W" }.count == 80)
}

/// In each shipped theme its marks and edges stand out from its ground, and
/// it is drawn: to `.build/alert/`, to look at, with VX_ALERT_DRAW=1.
@Test func alertsAreDrawnInEachTheme() throws {
  let look = ProcessInfo.processInfo.environment["VX_ALERT_DRAW"] != nil
  let dir = "\(repository)/.build/alert"
  if look { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
  let marks: [AlertMark] = [.information, .warning, .stop]
  for (n, (name, theme, fonts)) in try kitThemes().enumerated() {
    let ground = theme.style("alert.frame").fill
    for c in [theme.color("warning"), theme.color("alert"), theme.color("ink"), theme.style("alert.frame").stroke] {
      #expect(contrast(c, ground) >= 3, "\(name)")
    }
    var spec = changes
    spec.mark = marks[n % 3]
    var w = try Asked(spec, width: 480, height: 260)
    w.u.painter = Painter(theme: theme, fonts: fonts, cache: GlyphCache(coverageSize: 512, fieldSize: 128))
    w.frame()
    w.press(.tab)
    var c = Canvas(width: 480, height: 260, color: theme.color("chrome"))
    w.u.painter.render(into: &c)
    #expect(c.pixels.contains { $0 & 0xFF_FFFF != theme.color("chrome") & 0xFF_FFFF })
    guard look else { continue }
    var ppm = Array("P6\n\(c.width) \(c.height)\n255\n".utf8)
    for p in c.pixels { ppm += [UInt8(p >> 16 & 0xFF), UInt8(p >> 8 & 0xFF), UInt8(p & 0xFF)] }
    try Data(ppm).write(to: URL(filePath: "\(dir)/\(name).ppm"))
  }
}
