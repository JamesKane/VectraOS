// SPDX-License-Identifier: BSD-3-Clause

// Choices: a check box for on or off, radio buttons for one of several, and
// a group that frames controls under a legend (the HIG audit's KC5 and
// KC4). A button that says "Off" is a switch pretending to be a command; a
// check box shows its state and a radio set shows its choice among the
// others (Haiku's HIG: check boxes for on and off, radio buttons for one
// of several, groups for related controls). The parts are the theme's
// `check`, `radio` and `group`.

extension UI {
  /// A check box: its mark and `text`; whether it was clicked this frame
  /// (a click, or Space or Enter on it focused), when `isOn` is to flip.
  @discardableResult
  public mutating func checkbox(_ id: String, _ text: String, isOn: Bool) -> Bool {
    choice(id, text, isOn: isOn, mark: "check")
  }

  /// A radio button: one of a set, a disc marking the chosen one; whether
  /// it was clicked this frame (it is then the set's choice).
  @discardableResult
  public mutating func radio(_ id: String, _ text: String, isOn: Bool) -> Bool {
    choice(id, text, isOn: isOn, mark: "radio")
  }

  mutating func choice(_ id: String, _ text: String, isOn: Bool, mark: String) -> Bool {
    let s = open(id, class: "label", width: .children(), height: .children(), axis: .horizontal,
                 flags: [.clickable, .focusable])
    accessible(.toggle, label: text, states: isOn ? .checked : [])
    let size = Theme.cqw(1.1), gap = Theme.cqw(0.5)
    let round = mark == "radio"
    let held = s.held && s.hovered
    custom("mark", width: .pixels(size + gap), height: .percent(1)) { p, r in
      let style = p.theme.style(isOn ? mark + ".on" : mark)
      let y = r.y + (r.height - size) / 2
      p.shape(r.x, y, size, size, style)
      if held && !isOn {
        var press = Style(fill: style.stroke, ink: style.ink)
        press.radius = round ? size / 2 : 0
        let inset = size * 0.3
        p.shape(r.x + inset, y + inset, size - 2 * inset, size - 2 * inset, press)
      }
      if isOn {
        // A check's mark is a square in its ink, a radio's a disc.
        let inset = size * 0.22
        var inner = Style(fill: style.ink, ink: style.ink)
        inner.radius = round ? (size - 2 * inset) / 2 : 0
        p.shape(r.x + inset, y + inset, size - 2 * inset, size - 2 * inset, inner)
      }
    }
    box("text", class: "label", text: text, flags: [.text])
    close()
    return s.clicked
  }

  /// A group (closed by `close()`): its children in a framed area under
  /// `legend`, which sits over the frame's top edge. A group says its
  /// controls belong together.
  public mutating func openGroup(_ id: String, legend: String, width: Size = .percent(1)) {
    let frame = theme.style("group"), legendStyle = theme.style("group.legend")
    let half = painter.lineHeight(legendStyle) / 2
    open(id, class: "default", width: width, height: .children(), axis: .vertical)
    let me = boxes.count - 1
    boxes[me].style.padding = (frame.padding.top + half, frame.padding.right, frame.padding.bottom, frame.padding.left)
    accessible(.group, label: legend)
    drawers.append((boxes[me].key, { p, r in
      p.shape(r.x, r.y + half, r.width, r.height - half, frame)
      // The legend over the frame's top edge, on the window's ground.
      let lw = p.measure(legend, legendStyle)
      p.fill(r.x + frame.padding.left - 4, r.y, lw + 8, 2 * half, p.theme.color("chrome"))
      p.text(legend, r.x + frame.padding.left, r.y, legendStyle)
    }))
  }
}
