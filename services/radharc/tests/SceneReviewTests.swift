// SPDX-License-Identifier: BSD-3-Clause

// The scene review's checks (wave 6 of docs/review.md): each fails on the code as it was reviewed, for the reason its
// comment gives. State and counts only, no clocks.

import Radharc
import Testing

/// A mode change moves a panel (`keep`), and a zoomed window's area is what the panel leaves, so it is worked out
/// after the panel has moved. The loop works the zoomed window out first, against the panel's old place.
@Test func aZoomedWindowFollowsAPanelsNewPlaceOnAModeChange() {
  let s = Scene(width: 800, height: 600)
  let (bar, _) = s.open(title: "bar", width: 800, height: 30)
  _ = s.setPanel(bar.id, true)
  _ = s.place(bar.id, x: 0, y: 570)
  let (w, _) = s.open(title: "w", width: 300, height: 200)
  _ = s.zoom(w.id)
  #expect(w.zoomed && w.frame.maxY == 570)
  _ = s.resize(width: 1000, height: 800)
  #expect(bar.frame.y == 770)
  #expect(w.frame.maxY == bar.frame.y)
}

/// Embedding a view as an id another view has replaces that one, which stops showing: the screen where it was is
/// damaged, as `unembed` and a replaced `embed` of the same view do.
@Test func aReplacedViewsPlaceIsDamaged() {
  let s = Scene(width: 800, height: 600)
  let (host, _) = s.open(title: "host", width: 400, height: 300)
  let (v1, _) = s.openView(title: "one", width: 50, height: 50)
  let (v2, _) = s.openView(title: "two", width: 50, height: 50)
  _ = s.embed(host: host.id, view: v1.id, id: 1, area: Rect(x: 10, y: 10, width: 50, height: 50))
  _ = s.takeDamage()
  _ = s.embed(host: host.id, view: v2.id, id: 1, area: Rect(x: 300, y: 200, width: 50, height: 50))
  let old = Rect(x: host.content.x + 10, y: host.content.y + 10, width: 50, height: 50)
  let d = s.takeDamage()
  #expect(d.intersection(old) == old)
}

/// A panel's frame is its content: a press a border's width outside it is on what lies beneath, not on the panel
/// (`borderRect` is the decorated window's, and `hit` uses it for every kind).
@Test func aPressJustOutsideAPanelIsNotThePanels() {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 400, height: 300)
  _ = s.move(w.id, x: 50, y: 50)
  let (bar, _) = s.open(title: "bar", width: 200, height: 30)
  _ = s.setPanel(bar.id, true)
  _ = s.place(bar.id, x: 100, y: 100)
  #expect(bar.frame == bar.content)
  _ = s.moveTo(bar.content.x - 3, bar.content.y + 10)
  #expect(!bar.frame.contains(s.pointer.x, s.pointer.y))
  #expect(s.pointerTarget()?.window == w.id)
}

/// The same for a popup: a menu's own surface takes no press from beyond its edge.
@Test func aPressJustOutsideAPopupIsNotThePopups() {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 400, height: 300)
  _ = s.move(w.id, x: 50, y: 50)
  let (p, _) = s.openPopup(owner: w.id, title: "menu", x: 100, y: 100, width: 100, height: 50)!
  _ = s.moveTo(p.content.x - 3, p.content.y + 10)
  #expect(!p.frame.contains(s.pointer.x, s.pointer.y))
  #expect(s.pointerTarget()?.window == w.id)
}

/// A popup is the last in the stack but is never what focus falls to: closing the focused window gives it to the top
/// window, not to another window's menu.
@Test func closingTheFocusedWindowDoesNotFocusAPopup() {
  let s = Scene(width: 800, height: 600)
  let (a, _) = s.open(title: "a", width: 200, height: 100)
  let (b, _) = s.open(title: "b", width: 200, height: 100)
  let (p, _) = s.openPopup(owner: b.id, title: "menu", x: 10, y: 10, width: 50, height: 40)!
  _ = s.top(a.id)
  #expect(s.focused == a.id && s.windows.last === p)
  _ = s.close(a.id)
  #expect(s.focused != p.id)
  #expect(s.focused == b.id)
}

/// Zooming a window of another workspace focuses it while it is not shown: `top` and `show` switch to its workspace
/// first, `zoom` doesn't.
@Test func zoomingAWindowOnAnotherWorkspaceDoesNotFocusItUnshown() {
  let s = Scene(width: 800, height: 600)
  let (a, _) = s.open(title: "a", width: 200, height: 100)
  _ = s.switchTo(2)
  #expect(a.away)
  _ = s.zoom(a.id)
  #expect(a.shows || s.focused != a.id)
}

/// Fullscreen raises and focuses the window, and a hidden one is not shown by it: focus is left on a window nobody
/// can see or hit.
@Test func fullscreenOnAHiddenWindowDoesNotFocusItHidden() {
  let s = Scene(width: 800, height: 600)
  let (a, _) = s.open(title: "a", width: 200, height: 100)
  _ = s.hide(a.id)
  #expect(a.hidden)
  _ = s.setFullscreen(a.id, true)
  #expect(a.shows || s.focused != a.id)
}

/// A press under way is judged again at each move: a window that went fullscreen under its tab's drag stays the
/// screen.
@Test func aTabDragDoesNotMoveAWindowThatWentFullscreen() {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 200, height: 100)
  let tab = w.tab
  _ = s.moveTo(tab.x + 4, tab.y + 4)
  _ = s.button(down: true)
  _ = s.moveBy(10, 10)
  _ = s.setFullscreen(w.id, true)
  _ = s.moveBy(30, 30)
  #expect(w.content == Rect(x: 0, y: 0, width: 800, height: 600))
}

/// Likewise a window sent to another workspace under the drag: it is not shown, and the pointer doesn't move it.
@Test func aTabDragDoesNotMoveAWindowOnAnotherWorkspace() {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 200, height: 100)
  let tab = w.tab
  _ = s.moveTo(tab.x + 4, tab.y + 4)
  _ = s.button(down: true)
  _ = s.moveBy(10, 10)
  _ = s.switchTo(2)
  let at = w.content
  _ = s.moveBy(30, 30)
  #expect(w.away)
  #expect(w.content == at)
}

/// A present that names images that were never added is not tracked once released: what a client can make the
/// service keep is bounded by what is shown or queued.
@Test func presentsNamingUnknownImagesAreNotKept() {
  var w = WindowPresents()
  var r: [ImageRelease] = []
  for n in Int64(1)...50 {
    #expect(w.take(present(n, [UInt32(1000 + n)]), drawn: drawn([n]), releases: &r))
    _ = w.latch(drawn: drawn([n]), releases: &r)
  }
  #expect(w.trackedImages <= 2)
}

/// One focus rule: a client's request moves focus or raises only while the focused window is the same client's.
@Test func aPopupFromAnotherClientDoesNotTakeFocus() {
  let s = Scene(width: 800, height: 600)
  let (a, _) = s.open(title: "a", width: 200, height: 100)
  a.owner = "alpha"
  let (b, _) = s.open(title: "b", width: 200, height: 100)
  b.owner = "beta"
  #expect(s.focused == b.id)
  let (_, effects) = s.openPopup(owner: a.id, title: "menu", x: 5, y: 5, width: 40, height: 30)!
  #expect(s.focused == b.id)
  #expect(!effects.contains(.focus(window: a.id)))
  // Its own client's focused window: the owner is focused, as before.
  _ = s.top(a.id)
  let (_, own) = s.openPopup(owner: a.id, title: "menu", x: 5, y: 5, width: 40, height: 30)!
  #expect(s.focused == a.id && !own.contains(.focus(window: b.id)))
}

@Test func fullscreenFromAnotherClientKeepsFocusAndPlace() {
  let s = Scene(width: 800, height: 600)
  let (a, _) = s.open(title: "a", width: 200, height: 100)
  a.owner = "alpha"
  let (b, _) = s.open(title: "b", width: 200, height: 100)
  b.owner = "beta"
  let stack = s.windows.map { $0.id }
  _ = s.setFullscreen(a.id, true)
  #expect(a.fullscreen && a.content == Rect(x: 0, y: 0, width: 800, height: 600))
  #expect(s.focused == b.id && s.windows.map { $0.id } == stack)
  // Its own client's, while it is focused: raised and focused.
  _ = s.setFullscreen(b.id, true)
  #expect(s.focused == b.id && s.windows.last === b)
}

/// Roles are exclusive.
@Test func rolesRefuseViewsPopupsAndEachOther() {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 200, height: 100)
  let (v, _) = s.openView(title: "v", width: 20, height: 20)
  let (p, _) = s.openPopup(owner: w.id, title: "m", x: 0, y: 0, width: 20, height: 20)!
  #expect(s.setDesktop(v.id, true) == [] && !v.desktop)
  #expect(s.setDesktop(p.id, true) == [] && !p.desktop)
  #expect(s.setFullscreen(v.id, true) == [] && !v.fullscreen)
  #expect(s.setFullscreen(p.id, true) == [] && !p.fullscreen)
  _ = s.setPanel(w.id, true)
  #expect(s.setDesktop(w.id, true) == [] && !w.desktop)
  #expect(s.setFullscreen(w.id, true) == [] && !w.fullscreen)
  _ = s.setPanel(w.id, false)
  _ = s.setDesktop(w.id, true)
  #expect(w.desktop)
  #expect(s.setFullscreen(w.id, true) == [] && !w.fullscreen)
}

/// Direct scanout is not offered while a popup is drawn over the fullscreen window.
@Test func aPopupOverAFullscreenWindowIsNotSkippedByScanout() {
  let s = Scene(width: 800, height: 600)
  let (w, _) = s.open(title: "w", width: 200, height: 100)
  _ = s.setFullscreen(w.id, true)
  #expect(s.fullscreenOnTop === w)
  _ = s.openPopup(owner: w.id, title: "m", x: 0, y: 0, width: 20, height: 20)
  #expect(s.fullscreenOnTop == nil)
}
