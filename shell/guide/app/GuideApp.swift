// SPDX-License-Identifier: BSD-3-Clause

// guide's window (guide(4)): AmigaGuide's buttons, Contents, Index,
// Retrace and the page before and after, over the place the viewer is at: the
// sections and their pages, the Index's words, or a page rendered as
// man(1) prints it, each `name(N)` in it a link. A link, a page in the
// Contents or a word in the Index only moves the viewer: nothing runs.

import Guide
import GuideViewer
import Kit
import UICore

/// What the window asks of its host: a page's bytes.
public protocol GuideHost: AnyObject {
  func read(_ entry: ManualEntry) -> [UInt8]?
}

public final class GuideApp: App {
  public var host: GuideHost?
  public let library: ManualLibrary
  public var viewer = ManualViewer()
  /// The page shown, rendered: its lines, kept until the place changes.
  var rendered: (place: ManualViewer.Place, lines: [[UInt8]])?
  /// The text's width, in columns.
  public var columns = 72

  public init(library: ManualLibrary, host: GuideHost?) {
    self.library = library
    self.host = host
  }

  /// The name of the menu item that opens it, never the place the viewer is at (the page
  /// is shown in the window).
  public var title: String { "Guide" }

  /// Alt-Q: the host ends it.
  public var onQuit: (() -> Void)?

  public var actions: [ActionHandler] {
    [ActionHandler(Action("guide.quit", .quit)) { [self] _ in onQuit?() },
     ActionHandler(Action("guide.contents", label: "Contents")) { [self] _ in viewer.go(.contents) },
     ActionHandler(Action("guide.index", label: "Index")) { [self] _ in viewer.go(.index) },
     ActionHandler(Action("guide.retrace", label: "Retrace", key: KeyPress(.left, alt: true))) { [self] _ in viewer.retrace() },
     ActionHandler(Action("guide.previous", label: "Previous page", key: KeyPress(.pageUp, alt: true))) { [self] _ in
       viewer.browse(forward: false, in: library)
     },
     ActionHandler(Action("guide.next", label: "Next page", key: KeyPress(.pageDown, alt: true))) { [self] _ in
       viewer.browse(forward: true, in: library)
     }]
  }

  /// Goes to the page a link names, if the manual has it; whether it did.
  @discardableResult
  public func follow(_ name: String, section: Int?) -> Bool {
    guard let e = library.find(name, section: section) else { return false }
    viewer.go(.page(e))
    return true
  }

  /// The page's lines, rendered for `columns`; a page that can't be read
  /// says so.
  public func lines(_ e: ManualEntry) -> [[UInt8]] {
    if let r = rendered, r.place == .page(e) { return r.lines }
    var text = Array("\(e.title): can't be read\n".utf8)
    if let bytes = host?.read(e), let page = try? Page(bytes, file: e.path),
      let out = try? Render.text(page, width: columns)
    {
      text = out
    }
    let lines = text.split(separator: 0x0A, omittingEmptySubsequences: false).map(Array.init)
    rendered = (.page(e), lines)
    return lines
  }

  /// Whether a page is shown, so that there is one before and after.
  var onPage: Bool { if case .page = viewer.place { true } else { false } }

  public var body: Group {
    VStack(width: .percent(1), height: .percent(1)) {
      MenuBar([MenuSpec("File", ["guide.quit"]),
               MenuSpec("Go", entries: [MenuItem("guide.contents", checked: viewer.place == .contents),
                                        MenuItem("guide.index", checked: viewer.place == .index),
                                        MenuItem("guide.retrace", dimmed: viewer.history.isEmpty, ruleBefore: true),
                                        MenuItem("guide.previous", dimmed: !onPage),
                                        MenuItem("guide.next", dimmed: !onPage)])])
      GuideView(app: self)
    }
  }
}

struct GuideView: View {
  let app: GuideApp

  func build(_ c: inout BuildContext, id: String) {
    let a = app
    let cq = Theme.cqw
    c.ui.open("guide", class: "pane", width: .percent(1), height: .grow(), axis: .vertical, flags: [.background])
    // AmigaGuide's buttons.
    c.ui.open("buttons", width: .percent(1), height: .children(), axis: .horizontal)
    if c.ui.button("contents", "Contents") { a.viewer.go(.contents) }
    c.ui.box("g1", width: .pixels(cq(0.4)), height: .pixels(0))
    if c.ui.button("index", "Index") { a.viewer.go(.index) }
    c.ui.box("g2", width: .pixels(cq(0.4)), height: .pixels(0))
    if c.ui.button("retrace", "Retrace") { a.viewer.retrace() }
    c.ui.box("g3", width: .pixels(cq(0.4)), height: .pixels(0))
    if c.ui.button("previous", "Previous page") { a.viewer.browse(forward: false, in: a.library) }
    c.ui.box("g4", width: .pixels(cq(0.2)), height: .pixels(0))
    if c.ui.button("next", "Next page") { a.viewer.browse(forward: true, in: a.library) }
    c.ui.close()
    c.ui.box("rule", class: "menu.rule", width: .percent(1), height: .pixels(1), flags: [.background])
    // The place scrolls under the bar and the buttons, which stay.
    c.ui.openScroll("place", width: .percent(1), height: .grow())
    switch a.viewer.place {
    case .contents:
      for s in a.library.sections {
        c.ui.box("section.\(s)", class: "heading", text: "Section \(s)", flags: [.text])
        for e in a.library.pages(in: s) {
          c.ui.open("entry.\(e.path)", width: .percent(1), height: .children(), axis: .horizontal)
          let link = c.ui.box("name", class: "label.link", text: e.title, flags: [.text, .clickable, .focusable])
          c.ui.accessible(.button, label: e.title)
          c.ui.box("summary", class: "label.dim", text: "  " + e.summary, flags: [.text])
          c.ui.close()
          if link.clicked { a.viewer.go(.page(e)) }
        }
      }
    case .index:
      for (i, w) in a.library.index.enumerated() {
        c.ui.open("word.\(i)", width: .percent(1), height: .children(), axis: .horizontal)
        c.ui.box("word", class: "label", text: w.word + "  ", flags: [.text])
        let link = c.ui.box("page", class: "label.link", text: w.entry.title, flags: [.text, .clickable, .focusable])
        c.ui.accessible(.button, label: w.word + " " + w.entry.title)
        c.ui.close()
        if link.clicked { a.viewer.go(.page(w.entry)) }
      }
    case .page(let e):
      for (n, line) in a.lines(e).enumerated() {
        c.ui.open("line.\(n)", width: .percent(1), height: .children(), axis: .horizontal)
        var at = 0
        let links = ManualLinks.find(in: line)
        for (k, l) in links.enumerated() {
          if l.range.lowerBound > at {
            c.ui.box("t\(k)", class: "code.text", text: String(decoding: line[at..<l.range.lowerBound], as: UTF8.self),
                     flags: [.text])
          }
          let title = String(decoding: line[l.range], as: UTF8.self)
          let link = c.ui.box("l\(k)", class: "label.link", text: title, flags: [.text, .clickable, .focusable])
          c.ui.accessible(.button, label: title)
          if link.clicked { a.follow(l.name, section: l.section) }
          at = l.range.upperBound
        }
        let rest = at < line.count ? String(decoding: line[at...], as: UTF8.self) : " "
        c.ui.box("rest", class: "code.text", text: rest, flags: [.text])
        c.ui.close()
      }
    }
    c.ui.close()
    c.ui.close()
  }
}
