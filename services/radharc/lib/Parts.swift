// SPDX-License-Identifier: BSD-3-Clause

// Zooming and tiling a window in `space`. A window fills a part of what the
// menu bars' strip and the panels leave of its output (`freeArea`): the
// whole of it, zoomed, or a half, a third, two thirds or a quarter, tiled.
// It is one state (`zoomedFrom`, `part`), kept until the window is put
// back, moved or resized, and worked out again when the area changes.
// (A workspace's `tile` mode is another thing: there a layout places every
// window, Workspaces.swift.)

/// A part of an output's free area.
public enum ScreenPart: String, CaseIterable, Sendable {
  case whole
  case left, right
  case leftThird = "left-third", middleThird = "middle-third", rightThird = "right-third"
  case leftTwoThirds = "left-two-thirds", rightTwoThirds = "right-two-thirds"
  case topLeft = "top-left", topRight = "top-right", bottomLeft = "bottom-left", bottomRight = "bottom-right"

  /// The one that `ctl` calls `word`.
  public init?(word: String) {
    guard let p = Self.allCases.first(where: { same($0.rawValue, word) }) else { return nil }
    self = p
  }

  /// What the window menu calls it.
  var label: String {
    switch self {
    case .whole: "Zoom"
    case .left: "Left half"
    case .right: "Right half"
    case .leftThird: "Left third"
    case .middleThird: "Middle third"
    case .rightThird: "Right third"
    case .leftTwoThirds: "Left two thirds"
    case .rightTwoThirds: "Right two thirds"
    case .topLeft: "Top left"
    case .topRight: "Top right"
    case .bottomLeft: "Bottom left"
    case .bottomRight: "Bottom right"
    }
  }

  /// Whether it is the first of its kind, below a rule in the menu.
  var startsGroup: Bool { self == .leftThird || self == .leftTwoThirds || self == .topLeft }

  /// Its edges: across in sixths, down in halves.
  var edges: (x0: Int, x1: Int, y0: Int, y1: Int) {
    switch self {
    case .whole: (0, 6, 0, 2)
    case .left: (0, 3, 0, 2)
    case .right: (3, 6, 0, 2)
    case .leftThird: (0, 2, 0, 2)
    case .middleThird: (2, 4, 0, 2)
    case .rightThird: (4, 6, 0, 2)
    case .leftTwoThirds: (0, 4, 0, 2)
    case .rightTwoThirds: (2, 6, 0, 2)
    case .topLeft: (0, 3, 0, 1)
    case .topRight: (3, 6, 0, 1)
    case .bottomLeft: (0, 3, 1, 2)
    case .bottomRight: (3, 6, 1, 2)
    }
  }

  /// Its place in `r`: two that meet share the edge, to the pixel.
  func area(in r: Rect) -> Rect {
    let e = edges
    let x0 = r.x + r.width * e.x0 / 6, x1 = r.x + r.width * e.x1 / 6
    let y0 = r.y + r.height * e.y0 / 2, y1 = r.y + r.height * e.y1 / 2
    return Rect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
  }
}

extension Scene {
  /// Zooms window `id` (its zoom box): to the whole of what is free on its
  /// output, or back to where it was. nil if there's no such window.
  public func zoom(_ id: UInt32) -> [SceneEffect]? { fill(id, .whole) }

  /// Window `id` to `part` of what is free on its output, or, there
  /// already, back to where it was; raised and focused, with a configure.
  /// nil if there's no such window.
  public func fill(_ id: UInt32, _ part: ScreenPart) -> [SceneEffect]? {
    guard let w = window(id) else { return nil }
    let there = w.zoomed && w.part == part
    guard there || (part == .whole ? !w.undecorated && !w.isView && w.zoomable : canFill(w, part)) else { return [] }
    guard !w.undecorated, !w.isView else { return [] }
    // Its workspace is shown, and a hidden window shows again, as `top` does.
    var pre: [SceneEffect] = w.away ? (switchTo(w.workspace) ?? []) : []
    if w.hidden {
      w.hidden = false
      add(damage: w.painted)
      pre += rearrange(w)
    }
    // Tiled by a layout, its zoom box makes it first in the order (the master).
    if w.tiled {
      spaces[w.workspace - 1].order.removeAll { $0 == id }
      spaces[w.workspace - 1].order.insert(id, at: 0)
      raise(id)
      return pre + rearrange(w) + focus(id)
    }
    add(damage: w.painted)
    if there, let back = w.zoomedFrom {
      w.content = back
      w.zoomedFrom = nil
    } else {
      // From one part to another, it goes back to where it was before the first.
      if w.zoomedFrom == nil { w.zoomedFrom = w.content }
      w.part = part
      w.content = zoomArea(for: w)
    }
    w.asked = (w.content.width, w.content.height)
    raise(id)
    add(damage: w.painted)
    if w.placed { pre.append(.moved(window: id, x: w.content.x, y: w.content.y)) }
    return pre + [configure(w)] + focus(id)
  }

  /// Whether window `w` can be tiled to `part`: it has a frame, zooms and
  /// resizes, no layout places it, and it may be that small.
  public func canFill(_ w: SceneWindow, _ part: ScreenPart) -> Bool {
    guard !w.undecorated, !w.isView, w.zoomable, w.resizable else { return false }
    if w.workspace > 0, w.workspace <= spaces.count, spaces[w.workspace - 1].mode == .tile { return false }
    let room = content(of: w, in: part)
    return UIScale.device(w.limits.minWidth, w.scale) <= room.width && UIScale.device(w.limits.minHeight, w.scale) <= room.height
  }

  /// The content that window `w`'s frame leaves it in `part`.
  private func content(of w: SceneWindow, in part: ScreenPart) -> Rect {
    let area = part.area(in: freeArea(of: output(holding: w.frame).area, excluding: w))
    let b = w.border, t = w.tabHeight
    return Rect(x: area.x + b, y: area.y + t + b, width: area.width - 2 * b, height: area.height - t - 2 * b)
  }

  /// Where window `w`'s content goes zoomed or tiled: its part of the
  /// output less what a panel takes (Be's zoom leaves the Deskbar its
  /// corner), inside the window's own frame, and no smaller than it said
  /// it may be. Each panel on the screen leaves the larger of what lies
  /// left, right, above and below it.
  public func zoomArea(for w: SceneWindow) -> Rect {
    let r = content(of: w, in: w.part)
    let (minW, minH) = (max(1, UIScale.device(w.limits.minWidth, w.scale)), max(1, UIScale.device(w.limits.minHeight, w.scale)))
    return Rect(x: r.x, y: r.y, width: UIScale.fit(max(minW, r.width), w.scale), height: UIScale.fit(max(minH, r.height), w.scale))
  }

  /// Window `w`, dragged by its tab out of the part it filled: the size it
  /// had before, its tab still under the pointer.
  func pullOut(_ w: SceneWindow) -> [SceneEffect] {
    guard let back = w.zoomedFrom else { return [] }
    w.zoomedFrom = nil
    guard (back.width, back.height) != (w.content.width, w.content.height) else { return [] }
    w.content.width = back.width
    w.content.height = back.height
    w.asked = (back.width, back.height)
    return [configure(w)]
  }
}
