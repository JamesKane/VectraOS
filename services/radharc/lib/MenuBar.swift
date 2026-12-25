// SPDX-License-Identifier: BSD-3-Clause

// The menu bar at the top of the screen, where the user has it there: each
// output keeps a strip along its top, and the focused window's own bar, a
// surface its program draws as it would one in the window, shows in the
// strip of the output that holds the window.
//
// The scene places the strip and the bars and says which one shows; a
// program chooses neither. A bar is a popup of its window (`popupOf`) with
// a place of its own, so that whatever leaves popups out leaves bars out.
// Each keeps its last present, so a change of focus swaps bars in the frame
// that shows it. A focused window with no bar has the strip's ground.

import Light

/// Where a window's menu bar goes, in logical pixels at the window's scale:
/// the bar's height, and the size of the output whose strip it is in. All 0:
/// in the window's own content.
public struct BarPlace: Equatable, Sendable {
  public var height = 0
  public var width = 0
  public var screenHeight = 0
  public init(height: Int = 0, width: Int = 0, screenHeight: Int = 0) {
    self.height = height
    self.width = width
    self.screenHeight = screenHeight
  }
}

extension Scene {
  /// Output `o`'s strip (empty: menu bars are in their windows).
  func strip(_ o: SceneOutput) -> Rect {
    Rect(x: o.area.x, y: o.area.y, width: menuBarHeight > 0 ? o.area.width : 0, height: UIScale.device(menuBarHeight, o.scale))
  }

  /// Where the strip ends, down the output that holds `r`; 0 with none.
  func stripBottom(_ r: Rect) -> Int {
    guard menuBarHeight > 0 else { return 0 }
    return strip(output(holding: r)).maxY
  }

  /// `r` without the strip.
  func belowStrip(_ r: Rect) -> Rect {
    let y = max(r.y, stripBottom(r))
    return Rect(x: r.x, y: y, width: r.width, height: max(0, r.maxY - y))
  }

  /// The screen below the tallest strip: the desktop's, and a layout's.
  var deskArea: Rect {
    var top = 0
    if menuBarHeight > 0 { for o in outputs { top = max(top, strip(o).maxY) } }
    return Rect(x: 0, y: top, width: width, height: max(1, height - top))
  }

  /// Where window `w`'s bar goes now.
  func barPlace(_ w: SceneWindow) -> BarPlace {
    guard menuBarHeight > 0, !w.fullscreen, !w.panel, !w.isView, w.popupOf == nil else { return BarPlace() }
    let o = output(holding: w.desktop ? w.content : w.frame)
    return BarPlace(height: menuBarHeight, width: UIScale.logicalCovering(o.area.width, w.scale),
                    screenHeight: UIScale.logical(o.area.height, w.scale))
  }

  /// Window `id` hears where its bar goes from now on, and where that is;
  /// nil if there is no such window.
  public func hearBarPlace(_ id: UInt32) -> BarPlace? {
    guard let w = window(id) else { return nil }
    w.hearsBar = true
    w.toldBar = barPlace(w)
    return w.toldBar
  }

  /// Window `owner`'s bar in the strip, and its first configure. nil if its
  /// place isn't the strip, or it has one.
  public func openMenuBar(owner: UInt32, title: String) -> (SceneWindow, [SceneEffect])? {
    guard let o = window(owner), barPlace(o).height > 0, !windows.contains(where: { $0.isBar && $0.popupOf == owner }) else {
      return nil
    }
    let p = SceneWindow(id: nextID, title: title, content: strip(output(holding: o.desktop ? o.content : o.frame)))
    nextID += 1
    p.popupOf = owner
    p.isBar = true
    p.scale = o.scale
    p.app = o.app
    p.owner = o.owner
    p.hidden = !showsBar(o)
    p.away = o.away
    windows.append(p)
    if p.shows { add(damage: p.painted) }
    return (p, [configure(p)])
  }

  /// Whether window `o`'s bar is the one in the strip.
  func showsBar(_ o: SceneWindow) -> Bool { o.id == focused && o.shows && barPlace(o).height > 0 }

  /// The window a popup is of in the end: the bar's window for a menu of it.
  public func root(_ w: SceneWindow) -> SceneWindow {
    var w = w
    while let up = w.popupOf, let o = window(up) { w = o }
    return w
  }

  /// Bar `p` where its window's output has its strip, at its window's scale.
  func settleBar(_ p: SceneWindow) -> [SceneEffect] {
    guard menuBarHeight > 0, let o = p.popupOf.flatMap({ window($0) }), !o.fullscreen else { return [] }
    let to = strip(output(holding: o.desktop ? o.content : o.frame))
    let resized = (to.width, to.height) != (p.content.width, p.content.height) || p.scale != o.scale
    guard resized || to != p.content else { return [] }
    if p.shows { add(damage: p.painted) }
    p.content = to
    p.scale = o.scale
    if p.shows { add(damage: p.painted) }
    guard resized else { return [] }
    p.asked = (to.width, to.height)
    return [configure(p)]
  }

  /// The windows whose bar's place changed since they were told it.
  func tellBarPlaces() -> [SceneEffect] {
    var effects: [SceneEffect] = []
    for w in windows where w.hearsBar {
      let now = barPlace(w)
      guard now != w.toldBar else { continue }
      w.toldBar = now
      effects.append(.barPlace(window: w.id, now))
    }
    return effects
  }

  /// Menu bars go to a strip `height` logical pixels tall at the top of each
  /// output, or back into their windows (0). Nothing stays under the strip:
  /// a window whose tab would be moves down, a panel at the screen's top is
  /// at the strip's end, zoomed windows and layouts take what is left.
  public func setMenuBar(height: Int) -> [SceneEffect] {
    guard height != menuBarHeight, height >= 0 else { return [] }
    closeMenu()
    let old = windows.map { stripBottom($0.frame) }
    menuBarHeight = height
    var effects: [SceneEffect] = []
    for (i, w) in windows.enumerated() where !w.isView && w.popupOf == nil && !w.desktop {
      let top = stripBottom(w.frame)
      if w.panel {
        if w.content.y == old[i] || w.content.y < top { w.content.y = top } else { continue }
        if w.placed { effects.append(.moved(window: w.id, x: w.content.x, y: w.content.y)) }
        continue
      }
      let least = top + (w.fullscreen ? UIScale.device(Scene.tabHeight + Scene.border, w.scale) : w.tabHeight + w.border)
      guard top > 0 else { continue }
      // Where it goes back to, too.
      if let y = w.spatial?.y, y < least { w.spatial?.y = least }
      if let y = w.windowed?.y, y < least { w.windowed?.y = least }
      if let y = w.zoomedFrom?.y, y < least { w.zoomedFrom?.y = least }
      guard !w.fullscreen, !w.tiled, !w.zoomed, w.content.y < least else { continue }
      w.content.y = least
      if w.placed { effects.append(.moved(window: w.id, x: w.content.x, y: w.content.y)) }
    }
    for w in windows where w.zoomed && !w.fullscreen && !w.tiled {
      w.content = zoomArea(for: w)
      w.asked = (w.content.width, w.content.height)
      effects.append(configure(w))
    }
    for n in spaces.indices where spaces[n].mode == .tile { effects.append(.arrange(workspace: n + 1)) }
    damageAll()
    return effects + settleScales()
  }
}
