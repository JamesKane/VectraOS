// SPDX-License-Identifier: BSD-3-Clause

// A window's shadow (D200): the theme's `window.shadow` part, drawn into the frame's image under the frame, so that the
// scene blends it in light over what lies beneath, at the window's own place in the stack. A theme with no such part, or
// with `shadow=none`, gives a window none, and its frame's room past the edge is the glow's alone.

import GlyphAtlas
import OpenType
import Radharc
import Testing
import TextLayout
import Themes
import UICore

/// A scene of one theme with window `Notes`, its frame set, at (60, 70) in a 400 by 300 screen.
func shadowed(_ name: String, variant: String? = nil, focused: Bool = true) throws -> (Scene, SceneWindow, WindowChrome, Theme) {
  let theme = try Theme.resolve(ThemeStack(theme: name, variant: variant), installed: installed)
  var painter = Painter(theme: theme, fonts: Fonts(theme: theme, from: allFonts()),
                        cache: GlyphCache(coverageSize: 512, fieldSize: 64))
  let s = Scene(width: 400, height: 300)
  s.decorations = Decorations(theme)
  let (w, _) = s.open(title: "Notes", width: 200, height: 100)
  _ = s.move(w.id, x: 60, y: 70)
  let c = WindowChrome(FrameTemplate(&painter, title: "Notes", focused: focused), contentWidth: 200, contentHeight: 100)
  s.setChrome(w.id, c)
  return (s, w, c, theme)
}

func composed(_ s: Scene) -> [UInt32] {
  var screen = [UInt32](repeating: 0, count: 400 * 300)
  screen.withUnsafeMutableBufferPointer { b in
    unsafe s.compose(Rect(x: 0, y: 0, width: 400, height: 300), into: b.baseAddress!, stride: 400) { _ in
      InlineArray(repeating: 0)
    }
  }
  return screen.map { $0 & 0xFF_FFFF }
}

/// The brightest channel of a pixel.
func level(_ p: UInt32) -> UInt32 { max(p >> 16 & 0xFF, p >> 8 & 0xFF, p & 0xFF) }

@Test(arguments: ["platinum-indigo", "neon-tab"])
func aShadowIsTheThemesPart(_ name: String) throws {
  let theme = try Theme.resolve(ThemeStack(theme: name), installed: installed)
  let s = try #require(Chrome.windowShadow(theme))
  // Down and to the right, of some darkness, blurred.
  #expect(s.x > 0 && s.y > 0 && s.blur > 0 && s.color >> 24 != 0)
  #expect(Chrome.shadowReach(theme) == max(s.x, s.y) + s.blur)
  // None where the theme says none: a high contrast variant, and a theme that has no such part.
  let plain = try Theme.resolve(ThemeStack(theme: name, variant: "high-contrast"), installed: installed)
  #expect(Chrome.windowShadow(plain) == nil && Chrome.shadowReach(plain) == 0)
  #expect(Chrome.windowShadow(Theme.base) == nil)
}

@Test(arguments: ["platinum-indigo", "neon-tab"])
func theFramesRoomHoldsTheShadow(_ name: String) throws {
  let (s, w, c, theme) = try shadowed(name)
  let reach = Int(Chrome.shadowReach(theme).rounded(.up))
  #expect(c.margin >= reach)
  // What the window paints is its frame and the room past it, so that damage covers the shadow.
  #expect(w.painted == Rect(x: w.frame.x - c.margin, y: w.frame.y - c.margin, width: w.frame.width + 2 * c.margin,
                            height: w.frame.height + 2 * c.margin))
  // Moved, the shadow's old and new places are damaged.
  _ = s.takeDamage()
  let old = w.painted
  _ = s.move(w.id, x: 90, y: 100)
  let damage = s.takeDamage()
  #expect(damage.intersection(old) == old.intersection(damage) && damage.contains(old.x, old.y)
    && damage.contains(w.painted.maxX - 1, w.painted.maxY - 1))
}

@Test(arguments: ["platinum-indigo", "neon-tab"])
func aWindowsShadowFallsBelowAndRightOfItsFrame(_ name: String) throws {
  // (Unfocused: Neon Tab's focused frame glows, in the cyan that hides the shadow beside it.)
  let (s, w, c, theme) = try shadowed(name, focused: false)
  let screen = composed(s)
  func at(_ x: Int, _ y: Int) -> UInt32 { screen[y * 400 + x] }
  let desk = s.decorations.desk
  let f = w.frame
  let sh = try #require(Chrome.windowShadow(theme))
  // Just outside the bottom right: darker than the desk.
  let nearBottom = at(w.content.x + 100, f.maxY + 1), nearRight = at(f.maxX + 1, w.content.y + 50)
  #expect(level(nearBottom) < level(desk) && level(nearRight) < level(desk), "\(name): the desk is darkened below and right")
  // The corner, where the offsets meet.
  #expect(level(at(f.maxX + 1, f.maxY + 1)) < level(desk))
  // Darker next to the frame than farther from it.
  #expect(level(at(w.content.x + 100, f.maxY + 1)) <= level(at(w.content.x + 100, f.maxY + 5)))
  // Far away: the desk itself, and past the frame's room on every side.
  #expect(at(f.maxX + c.margin + 4, f.maxY + c.margin + 4) == desk && at(380, 280) == desk && at(5, 5) == desk)
  #expect(at(f.maxX + c.margin + 1, w.content.y + 50) == desk && at(w.content.x + 100, f.maxY + c.margin + 1) == desk)
  // The light is at the top left: less shadow there than below and right at the same distance.
  let above = at(w.content.x + 100, f.y - 1 - Int(sh.y)), left = at(f.x - 1 - Int(sh.x), w.content.y + 50)
  #expect(level(above) >= level(nearBottom) && level(left) >= level(nearRight))
}

@Test func aThemeWithNoShadowGivesWindowsNone() throws {
  let (s, w, c, _) = try shadowed("platinum-indigo", variant: "high-contrast")
  #expect(c.margin == 0 && w.painted == w.frame)
  let screen = composed(s)
  let desk = s.decorations.desk
  let f = w.frame
  #expect(screen[(f.maxY + 1) * 400 + w.content.x + 100] == desk && screen[(w.content.y + 50) * 400 + f.maxX + 1] == desk)
}

/// A window above another throws its shadow on it, in light, at its own place in the stack: the lower window's content
/// is darker under the upper's shadow, and the same where the upper's shadow doesn't reach.
@Test func aShadowFallsOnTheWindowBeneath() throws {
  let theme = try Theme.resolve(ThemeStack(theme: "platinum-indigo"), installed: installed)
  var painter = Painter(theme: theme, fonts: Fonts(theme: theme, from: allFonts()),
                        cache: GlyphCache(coverageSize: 512, fieldSize: 64))
  let s = Scene(width: 400, height: 300)
  s.decorations = Decorations(theme)
  func open(_ title: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int) -> (SceneWindow, WindowChrome) {
    let (win, _) = s.open(title: title, width: w, height: h)
    _ = s.move(win.id, x: x, y: y)
    let c = WindowChrome(FrameTemplate(&painter, title: title, focused: false), contentWidth: w, contentHeight: h)
    s.setChrome(win.id, c)
    return (win, c)
  }
  let (low, _) = open("Low", 40, 60, 300, 200)
  // A layer of one colour, so that the lower window's content is a known light.
  low.layers = [Layer(image: 0, color: 0xFFC0_C0C0, rect: Rect(x: 0, y: 0, width: 300, height: 200))]
  let (high, _) = open("High", 80, 100, 100, 60)
  let screen = composed(s)
  func at(_ x: Int, _ y: Int) -> UInt32 { screen[y * 400 + x] }
  let f = high.frame
  // Right of the upper window's frame, over the lower's content: darker than the layer's colour.
  #expect(level(at(f.maxX + 1, f.y + 40)) < 0xC0)
  // Far from it on the lower window's content: the layer's own colour.
  #expect(at(low.content.x + 280, low.content.y + 20) == 0xC0C0C0)
  #expect(high.frame.maxX < low.content.maxX)
}

/// A shadowed window is composed, as any window: its frame's image, with alpha, is in the display list for a renderer to
/// blend, the CPU's and the GPU's alike, and direct scanout stays what it was (the renderer's own targets shown, not a
/// window's buffer).
@Test func aShadowedWindowIsComposedFromItsFramesImage() throws {
  let (s, w, c, _) = try shadowed("platinum-indigo")
  var list = DrawList()
  s.displayList(Rect(x: 0, y: 0, width: 400, height: 300), into: &list)
  let images = list.quads.filter { $0.kind == Quad.image && list.images[Int($0.texture)] == (w.id, Scene.chromeImage) }
  #expect(!images.isEmpty && images.allSatisfy { $0.color == UInt32(RadharcIPC.PixelAlpha.premultiplied.rawValue) })
  // The image reaches past the frame, into the room.
  #expect(images.contains { $0.rect.maxX > w.frame.maxX && $0.rect.maxY > w.frame.maxY })
  #expect(c.pixels.alpha == .premultiplied)
}

/// A window narrower than its frame's template (a tab and two corners wide) still has its right border and the room
/// beyond it whole: the template's right band is its own, and the left part is cut where they meet.
@Test(arguments: ["platinum-indigo", "neon-tab"])
func aNarrowWindowKeepsItsRightBorderAndShadow(_ name: String) throws {
  let theme = try Theme.resolve(ThemeStack(theme: name), installed: installed)
  var painter = Painter(theme: theme, fonts: Fonts(theme: theme, from: allFonts()),
                        cache: GlyphCache(coverageSize: 512, fieldSize: 64))
  let s = Scene(width: 400, height: 300)
  s.decorations = Decorations(theme)
  let title = "A longer title for a narrow window"
  let (w, _) = s.open(title: title, width: 40, height: 100)
  _ = s.move(w.id, x: 60, y: 70)
  let c = WindowChrome(FrameTemplate(&painter, title: title, focused: false), contentWidth: 40, contentHeight: 100)
  s.setChrome(w.id, c)
  let screen = composed(s)
  let desk = s.decorations.desk, f = w.frame
  let mid = w.content.y + 50
  // The outermost pixel of the right border is the frame's, not the body's fill continuing; the desk beyond is shaded.
  #expect(screen[mid * 400 + f.maxX - 1] != screen[mid * 400 + f.maxX - 3])
  #expect(level(screen[mid * 400 + f.maxX + 1]) < level(desk))
  #expect(screen[mid * 400 + f.maxX + c.margin + 1] == desk)
}
