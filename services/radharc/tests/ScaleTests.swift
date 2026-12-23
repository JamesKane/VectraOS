// SPDX-License-Identifier: BSD-3-Clause

// An output's UI scale (D203): what it defaults to, what the scene draws and hit-tests at it (the frame's geometry at
// 100%, 150% and 200%), where windows open, how a window moves between outputs of two scales, and the scale on the
// wire.

import GlyphAtlas
import IPC
import OpenType
@testable import Radharc
import Testing
import TextLayout
import Themes
import UICore

// MARK: The scale

@Test func percentsAreSnappedIn120thsWithin100And300() {
  #expect(UIScale.scale(percent: 100) == 120 && UIScale.scale(percent: 150) == 180 && UIScale.scale(percent: 300) == 360)
  #expect(UIScale.scale(percent: 125) == 150 && UIScale.scale(percent: 175) == 210)
  #expect(UIScale.scale(percent: 50) == 120 && UIScale.scale(percent: 900) == 360)
  #expect(UIScale.percent(180) == 150 && UIScale.percent(UIScale.scale(percent: 133)) == 133)
  // A logical length is whole device pixels, and at least one; a device length is logical rounded up.
  #expect(UIScale.device(5, 180) == 8 && UIScale.device(1, 150) == 1 && UIScale.device(1, 120) == 1 && UIScale.device(0, 360) == 0)
  #expect(UIScale.device(10, 180) == 15 && UIScale.logical(15, 180) == 10 && UIScale.logical(16, 180) == 11)
  // The pixels of a logical size are that size again, at every scale; resized, a window is within a pixel of its drag.
  #expect(UIScale.device(151, 180) == 227 && UIScale.device(101, 150) == 126 && UIScale.fit(1001, 180) == 1001)
  #expect(UIScale.fit(1000, 360) == 999 && UIScale.fit(1000, 120) == 1000 && UIScale.logicalCovering(1000, 180) == 667)
  #expect((1...400).allSatisfy { v in [120, 150, 180, 210, 240, 300, 360].allSatisfy { UIScale.logical(UIScale.device(v, $0), $0) == v } })
}

/// SC2: the board's 1920 by 1080 is 150%, the storyboard's size; the defaults are 25% steps of how much more than
/// 1280 by 720 the screen has.
@Test func theDefaultScaleComesFromTheScreensSize() {
  func percent(_ w: Int, _ h: Int, mm: Int = 0) -> Int { UIScale.percent(UIScale.automatic(width: w, height: h, millimetres: mm)) }
  #expect(percent(1920, 1080) == 150)
  #expect(percent(1280, 800) == 100 && percent(1024, 768) == 100 && percent(1366, 768) == 100)
  #expect(percent(1600, 900) == 125 && percent(2560, 1440) == 200 && percent(3840, 2160) == 300)
  // The shorter axis counts: a 1920 by 1200 screen is no larger than a 1920 by 1080 one; an ultrawide is as its height.
  #expect(percent(1920, 1200) == 150 && percent(3440, 1440) == 200)
  #expect(percent(7680, 4320) == 300)
  // Density can raise it, never lower it: a 13 inch 4K (300 mm wide, 340 dpi) is at the top, a 24 inch 1080p
  // (530 mm, 92 dpi) is as its pixels say, a 15 inch 1080p (340 mm, 143 dpi) as well.
  #expect(percent(3840, 2160, mm: 300) == 300 && percent(1920, 1080, mm: 530) == 150 && percent(1920, 1080, mm: 340) == 150)
  #expect(percent(1280, 800, mm: 190) == 175 && percent(1280, 800, mm: 340) == 100)
  #expect(UIScale.automatic(width: 0, height: 0) == 120)
}

@Test func anEdidGivesTheWidthInCentimetres() {
  var edid = [UInt8](repeating: 0, count: 128)
  edid[1...6] = [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
  edid[21] = 53
  #expect(UIScale.edidWidthMillimetres(edid) == 530)
  #expect(UIScale.edidWidthMillimetres([UInt8](repeating: 0, count: 128)) == 0 && UIScale.edidWidthMillimetres([]) == 0)
}

@Test func scaleWordsAreAutoOrWholePercents() {
  #expect(UIScale.percent(word: "auto") == 0 && UIScale.percent(word: "automatic") == 0 && UIScale.percent(word: "150") == 150 && UIScale.percent(word: "150%") == 150)
  #expect(UIScale.percent(word: "99") == nil && UIScale.percent(word: "301") == nil && UIScale.percent(word: "1x") == nil && UIScale.percent(word: "") == nil)
}

// MARK: The frame at a scale

func chromePainter(_ theme: String = "platinum-indigo") throws -> (Theme, Painter) {
  let t = try Theme.resolve(ThemeStack(theme: theme), installed: installed)
  return (t, Painter(theme: t, fonts: Fonts(theme: t, from: allFonts()), cache: GlyphCache(coverageSize: 512, fieldSize: 64)))
}

/// SC1: the frame's lengths are the theme's logical ones times the scale, in whole device pixels.
@Test(arguments: [(120, 5, 22, 16), (180, 8, 33, 24), (240, 10, 44, 32)])
func theFramesGeometryIsTheThemesLengthsTimesTheScale(_ scale: Int, _ border: Int, _ grip: Int, _ box: Int) throws {
  var (_, painter) = try chromePainter()
  let c = WindowChrome(FrameTemplate(&painter, title: "Notes", focused: true, scale: scale), contentWidth: 200, contentHeight: 100)
  #expect(c.scale == scale && c.border == border && c.grip == grip && c.closeBox.width == box && c.zoomBox.width == box)
  // The tab is the theme's 24 logical pixels and a little (its font's line), times the scale.
  #expect(c.tabHeight >= 24 * scale / 120 && c.tabHeight <= 26 * scale / 120 + 1)
  // The frame's image is the frame, and its shadow's room all round.
  #expect(c.width == 200 + 2 * border + 2 * c.margin && c.height == 100 + c.tabHeight + 2 * border + 2 * c.margin)
  #expect(c.margin >= Int((Float(scale) / 120 * 10).rounded(.down)))
  #expect(c.fits(title: "Notes", focused: true, zoomable: true, scale: scale, contentWidth: 200, contentHeight: 100))
  #expect(!c.fits(title: "Notes", focused: true, zoomable: true, scale: 120 + (scale == 120 ? 60 : 0), contentWidth: 200, contentHeight: 100)
    || scale != 120)
}

/// The scene places the content below the tab and inside the border at any scale, the border's pixels are the theme's
/// at it, and the corner's marks are a grip's length from the corner.
@Test(arguments: [120, 180, 240])
func theWindowsPixelsAreAtTheirScaledOffsets(_ scale: Int) throws {
  var (theme, painter) = try chromePainter()
  let s = Scene(width: 800, height: 600)
  s.decorations = Decorations(theme)
  _ = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 800, height: 600), scale: scale)])
  let (w, _) = s.open(title: "Notes", width: 200, height: 100)
  #expect(w.scale == scale && w.content.width == UIScale.device(200, scale) && w.content.height == UIScale.device(100, scale))
  let c = WindowChrome(FrameTemplate(&painter, title: "Notes", focused: true, scale: scale), contentWidth: w.content.width,
                       contentHeight: w.content.height)
  s.setChrome(w.id, c)
  let f = w.frame
  #expect(w.content.y == f.y + c.tabHeight + c.border && w.content.x == f.x + c.border)
  #expect(f.width == w.content.width + 2 * c.border && w.tab.maxY + c.border == w.content.y)
  var screen = [UInt32](repeating: 0, count: 800 * 600)
  screen.withUnsafeMutableBufferPointer { b in
    unsafe s.compose(Rect(x: 0, y: 0, width: 800, height: 600), into: b.baseAddress!, stride: 800) { _ in InlineArray(repeating: 0) }
  }
  func at(_ x: Int, _ y: Int) -> UInt32 { screen[y * 800 + x] & 0xFF_FFFF }
  let midY = w.content.y + w.content.height / 2
  let dark = theme.color("outline") & 0xFF_FFFF, chrome = theme.color("chrome") & 0xFF_FFFF
  // Right and bottom: the outermost pixel the darkest; the ring at the border's depth is the content's edge.
  #expect(at(f.maxX - 1, midY) == dark && at(w.content.x + w.content.width / 2, f.maxY - 1) == dark)
  // The corner's marks, a grip's length from the corner, across the border, on the frame's own colour either side.
  let mark = at(f.maxX - c.border + c.border / 2, f.maxY - c.grip)
  #expect(mark != chrome && at(f.maxX - c.border + c.border / 2, f.maxY - c.grip - 2 * scale / 120 - 2) == chrome)
}

@Test(arguments: [120, 180, 240])
func theGrabbableBorderAndTheGripAreAtTheScale(_ scale: Int) throws {
  var (_, painter) = try chromePainter()
  let s = Scene(width: 800, height: 600)
  _ = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 800, height: 600), scale: scale)])
  let (w, _) = s.open(title: "Notes", width: 200, height: 100)
  let c = WindowChrome(FrameTemplate(&painter, title: "Notes", focused: true, scale: scale), contentWidth: w.content.width,
                       contentHeight: w.content.height)
  s.setChrome(w.id, c)
  let f = w.frame, midY = w.content.y + w.content.height / 2
  // The border is `border` pixels, and only it resizes.
  #expect(w.resizeEdges(f.x, midY) == Edges.left && w.resizeEdges(f.x + c.border - 1, midY) == Edges.left)
  #expect(w.resizeEdges(f.x + c.border, midY) == nil)
  // Within a grip's length of a corner the border moves both edges; past it, one.
  let both = w.resizeEdges(f.maxX - 1, f.maxY - c.grip)
  #expect(both?.horizontal == true && both?.vertical == true)
  #expect(w.resizeEdges(f.maxX - 1, f.maxY - c.grip - 1)?.vertical == false)
  #expect(w.gripLength == c.grip)
}

/// The scene's own frame, where a window has none of the theme's yet: the same lengths at the scale.
@Test(arguments: [(120, 5, 24, 10), (180, 8, 36, 15), (240, 10, 48, 20)])
func theScenesOwnFrameIsScaledToo(_ scale: Int, _ border: Int, _ tab: Int, _ box: Int) {
  let s = Scene(width: 800, height: 600)
  _ = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 800, height: 600), scale: scale)])
  let (w, _) = s.open(title: "abc", width: 300, height: 200)
  #expect(w.border == border && w.tabHeight == tab && w.closeBox.width == box && w.zoomBox.width == box)
  #expect(w.gripLength == UIScale.device(Scene.gripLength, scale) && w.minimum.width == UIScale.device(Scene.minWidth, scale))
  #expect(w.content.width == UIScale.device(300, scale) && w.frame.height == w.content.height + tab + 2 * border)
}

// MARK: Where windows open (SC3)

/// A window opens by the screen's size and the scale, not at pixels from a corner: the first in the middle, the next
/// cascaded a tab down and right, back to the start past the room for a few.
@Test func aWindowAt1080pIsNotInTheTopLeftCorner() {
  let s = Scene(width: 1920, height: 1080)
  _ = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 1920, height: 1080), scale: 180)])
  let (a, _) = s.open(title: "Find", width: 420, height: 300)
  // 630 by 450 pixels, in the middle but for the cascade's half run.
  #expect(a.content.width == 630 && a.content.height == 450)
  let cx = a.frame.x + a.frame.width / 2, cy = a.frame.y + a.frame.height / 2
  let step = a.tabHeight + a.border
  #expect(abs(cx - 960 + 4 * step) <= step && abs(cy - 540 + 4 * step) <= step)
  #expect(a.frame.x > 400 && a.frame.y > 100)
  let (b, _) = s.open(title: "Guide", width: 420, height: 300)
  #expect(b.content.x == a.content.x + step && b.content.y == a.content.y + step)
  // The run is eight steps; the ninth window is back at the first's place.
  var last = b
  for i in 0..<7 { last = s.open(title: "w\(i)", width: 420, height: 300).0 }
  #expect(last.content.x == a.content.x + 8 * step)
  #expect(s.open(title: "again", width: 420, height: 300).0.content.x == a.content.x)
}

@Test func aWindowOpensWhereTheOutputWithThePointerIsAndKeepsClearOfAPanel() {
  let s = Scene(width: 3000, height: 1000)
  _ = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 1000, height: 1000), scale: 120),
                    SceneOutput(area: Rect(x: 1000, y: 0, width: 2000, height: 1000), scale: 240)])
  _ = s.moveTo(2500, 500)
  let (w, _) = s.open(title: "Notes", width: 300, height: 200)
  #expect(w.scale == 240 && w.content.width == 600 && w.content.height == 400)
  #expect(w.frame.x >= 1000 && w.frame.maxX <= 3000)
  _ = s.moveTo(500, 500)
  let (v, _) = s.open(title: "Notes", width: 300, height: 200)
  #expect(v.scale == 120 && v.content.width == 300 && v.frame.maxX <= 1000)
  // A panel along the left of the first output is not covered by a window opened there.
  let (p, _) = s.open(title: "Deskbar", width: 100, height: 1000)
  _ = s.setPanel(p.id, true)
  _ = s.place(p.id, x: 0, y: 0)
  let (u, _) = s.open(title: "Notes", width: 300, height: 200)
  #expect(u.frame.x >= p.frame.maxX || u.scale != 120)
}

// MARK: Outputs of two scales

@Test func aWindowMovedToAnotherOutputKeepsItsLogicalSizeAndIsToldItsScale() {
  let s = Scene(width: 3000, height: 1000)
  _ = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 1000, height: 1000), scale: 120),
                    SceneOutput(area: Rect(x: 1000, y: 0, width: 2000, height: 1000), scale: 240)])
  _ = s.moveTo(500, 500)
  let (w, _) = s.open(title: "Notes", width: 300, height: 200)
  #expect(w.scale == 120 && w.content.width == 300)
  #expect(s.settleScales().isEmpty)
  _ = s.move(w.id, x: 1500, y: 300)
  let told = s.settleScales()
  #expect(w.scale == 240 && w.content.width == 600 && w.content.height == 400 && w.asked == (600, 400))
  #expect(told.count == 1)
  if case .configure(let id, let width, let height, _, _) = told[0] { #expect(id == w.id && width == 600 && height == 400) } else {
    Issue.record("not a configure: \(told)")
  }
  // And back.
  _ = s.move(w.id, x: 100, y: 300)
  _ = s.settleScales()
  #expect(w.scale == 120 && w.content.width == 300 && w.content.height == 200)
}

@Test func aPopupAndAViewAreAtTheirOwnersScale() {
  let s = Scene(width: 1920, height: 1080)
  _ = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 1920, height: 1080), scale: 180)])
  let (host, _) = s.open(title: "Host", width: 400, height: 300)
  let (pop, _) = s.openPopup(owner: host.id, title: "menu", x: 10, y: 20, width: 150, height: 90)!
  #expect(pop.scale == 180)
  let (view, _) = s.openView(title: "view", width: 100, height: 100)
  #expect(view.scale == 120)
  let told = s.embed(host: host.id, view: view.id, id: 1, area: Rect(x: 0, y: 0, width: 150, height: 90))
  #expect(view.scale == 180 && told?.isEmpty == false)
  // The output goes to 200%: the popup's place and size follow at the new scale.
  let effects = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 1920, height: 1080), scale: 240)])
  #expect(host.scale == 240 && pop.scale == 240 && view.scale == 240 && host.content.width == 800)
  #expect(pop.content.width == 200 && pop.content.height == 120 && pop.popupAt.x == 13 && effects.count >= 3)
}

@Test func theScaleOfAnOutputSetsTheCursorAndThePrompt() throws {
  let s = Scene(width: 3000, height: 1000)
  _ = s.setOutputs([SceneOutput(area: Rect(x: 0, y: 0, width: 1000, height: 1000), scale: 120),
                    SceneOutput(area: Rect(x: 1000, y: 0, width: 2000, height: 1000), scale: 300)])
  _ = s.moveTo(500, 500)
  #expect(s.cursorCell == 16 && s.cursorRect.width == 16)
  _ = s.moveTo(2500, 500)
  #expect(s.cursorCell == 40 && s.cursorRect.width == 40 && s.pointerScale == 300)
  // The arrow's tip is still its hotspot, and its shape is the base one's pixels, each repeated to fill the cell.
  #expect(s.cursorSheet[0] == 1 && s.cursorSheet[Scene.cursorMax * 3 + 1] == 1 && s.cursorSheet[39 * Scene.cursorMax + 39] == 0)
  // The prompt is on the output the pointer was on when it was asked, at that output's scale.
  let q = try ask("ask=confirm app=mail service=mail\n", id: s.newPromptID())
  s.ask(q, now: 0)
  let l = try #require(s.promptLayout)
  #expect(l.scale == 2 && l.panel.x >= 1000 && l.panel.maxX <= 3000)
  _ = s.moveTo(100, 100)
  #expect(try #require(s.promptLayout).scale == 2)
}

@Test func theFramesGlowAndClockFacesAreDrawnAtAScale() throws {
  var (_, painter) = try chromePainter()
  let one = ClockFace(&painter, text: "12:30", width: 90, height: 30, scale: 120)
  let two = ClockFace(&painter, text: "12:30", width: 90, height: 30, scale: 240)
  #expect(one.fits(text: "12:30", width: 90, height: 30) && !one.fits(text: "12:30", width: 90, height: 30, scale: 240))
  #expect(two.scale == 240)
  // At twice the scale the same text is wider: more of the face is inked.
  func inked(_ f: ClockFace) -> Int { (0..<(90 * 30)).filter { f.pixel($0) >> 24 != 0 }.count }
  #expect(inked(two) > inked(one))
}

// MARK: What the SDK makes of it

/// The SDK stops hard-coding `pixelWidth = width` and `scale = 120`: it takes a configure and the scaling before it
/// (`Configure.units`), and a client's painter at that scale (Kit's) snaps its logical size to the buffer's pixels.
@Test func aClientsPainterAtTheConfiguredScaleFillsItsBufferToTheLastPixel() throws {
  var (_, painter) = try chromePainter()
  let c = RadharcIPC.Configure(seq: 3, width: 1920, height: 1080, focused: true)
  let u = c.units(RadharcIPC.Scaling(seq: 3, width: 1280, height: 720, scale: 180))
  #expect(u.width == 1280 && u.height == 720 && u.pixelWidth == 1920 && u.pixelHeight == 1080 && u.scale == 180)
  painter.scale = UIScale.factor(u.scale)
  let box = painter.snapped(0, 0, Float(u.width), Float(u.height))
  #expect(box.width == 1920 && box.height == 1080)
  // One logical pixel is one whole device pixel at 100%, two at 150%, three at 250%: never a blurred 1.5.
  #expect(painter.hairline(1) == 2)
  painter.scale = UIScale.factor(300)
  #expect(painter.hairline(1) == 3)
  // Every size a client asks for is the buffer Radharc makes, and the painter's snap of it is the same pixels.
  for scale in [120, 150, 180, 210, 240, 300, 360] {
    painter.scale = UIScale.factor(scale)
    for logical in [64, 301, 420, 777, 1279] {
      let px = UIScale.device(logical, scale)
      let cfg = RadharcIPC.Configure(seq: 1, width: UInt32(px), height: UInt32(px), focused: false)
      let made = cfg.units(RadharcIPC.Scaling(seq: 1, width: UInt32(UIScale.logical(px, scale)),
                                              height: UInt32(UIScale.logical(px, scale)), scale: UInt32(scale)))
      #expect(made.width == logical && made.pixelWidth == px && made.scale == scale)
      #expect(Int(painter.snapped(0, 0, Float(logical), Float(logical)).width) == px)
    }
  }
}

/// A window that didn't ask for scales (a client built for protocol 13), a scaling for another configure, and a scale
/// no output has, are all the configure's pixels at 100%.
@Test func withoutAScalingAConfigureIsItsPixelsAt100() {
  let c = RadharcIPC.Configure(seq: 3, width: 1920, height: 1080, focused: true)
  for s in [nil, RadharcIPC.Scaling(seq: 2, width: 1280, height: 720, scale: 180),
            RadharcIPC.Scaling(seq: 3, width: 1280, height: 720, scale: 90),
            RadharcIPC.Scaling(seq: 3, width: 1280, height: 720, scale: 400),
            RadharcIPC.Scaling(seq: 3, width: 0, height: 720, scale: 180)] as [RadharcIPC.Scaling?] {
    let u = c.units(s)
    #expect(u.width == 1920 && u.height == 1080 && u.pixelWidth == 1920 && u.scale == 120)
  }
}

// MARK: The scale on the wire

/// A window's scale comes in a `scaling` event before its configure; the configure is as it was, so a client built
/// for protocol 13 reads it as before.
@Test func theScaleIsAnEventBeforeTheConfigureAndTheConfigureIsUnchanged() throws {
  let scaling = RadharcIPC.Scaling(seq: 9, width: 1280, height: 720, scale: 180)
  let message = try RadharcIPC.WindowEventSender.encodeScaling(scaling)
  let header = try message.header()
  guard case .scaling(let got)? = try RadharcIPC.WindowEvent._decodeIfKnown(header, message) else {
    Issue.record("not a scaling event")
    return
  }
  #expect(got == scaling)
  // The configure: the same fields as in version 13 (the buffer's size in pixels), its own ordinal.
  let c = RadharcIPC.Configure(seq: 9, width: 1920, height: 1080, focused: true)
  let configure = try RadharcIPC.WindowEventSender.encodeConfigure(c)
  guard case .configure(let back)? = try RadharcIPC.WindowEvent._decodeIfKnown(try configure.header(), configure) else {
    Issue.record("not a configure")
    return
  }
  let ordinal = try configure.header().ordinal
  #expect(back == c && ordinal != header.ordinal)
}

/// A window's first configure and its scale come in either order: the program ends with the same size and scale, and is told
/// again where it was given the configure without them.
@Test func aConfigureReadBeforeItsScaleIsMadeAgain() {
  let c = RadharcIPC.Configure(seq: 7, width: 239, height: 297, focused: false)
  let s = RadharcIPC.Scaling(seq: 7, width: 159, height: 198, scale: 180)
  // The scale first, as before each later configure.
  var before = WindowUnits(RadharcIPC.Configure(seq: 6, width: 10, height: 10, focused: false))
  let early = before.take(s)
  #expect(!early)
  before.take(c)
  // The configure first: at 100% until the scale comes, which says so.
  var after = WindowUnits(c)
  #expect(after.units == (239, 297, 239, 297, 120))
  let changed = after.take(s)
  #expect(changed)
  #expect(after.units == (159, 198, 239, 297, 180) && before.units == after.units)
  // Again, it changes nothing.
  let again = after.take(s)
  #expect(!again)
}

/// A popup is at its owner's scale from its first configure, before Radharc says so; its saying so changes nothing, and
/// another scale does.
@Test func aPopupIsAtItsOwnersScaleBeforeRadharcSaysSo() {
  let c = RadharcIPC.Configure(seq: 7, width: 239, height: 297, focused: false)
  var popup = WindowUnits(c, scale: 180, width: 159, height: 198)
  #expect(popup.units == (159, 198, 239, 297, 180))
  let same = popup.take(RadharcIPC.Scaling(seq: 7, width: 159, height: 198, scale: 180))
  #expect(!same)
  let other = popup.take(RadharcIPC.Scaling(seq: 7, width: 120, height: 149, scale: 240))
  #expect(other && popup.units.scale == 240 && popup.units.width == 120)
}
