// SPDX-License-Identifier: BSD-3-Clause

// A window's frame is Haiku's default decorator's (D199): a 5 px bevelled border outside the content, the tab sitting
// on it, boxes 16 square, 22 px of border at a corner marked and grabbed to resize. The sizes are the themes'
// `window.*` parts', not the code's, and the frame composed has its pixels at those offsets.

import GlyphAtlas
import OpenType
import Radharc
import Testing
import TextLayout
import Themes
import UICore

@Test(arguments: ["platinum-indigo", "neon-tab"])
func theFramesSizesAreTheThemes(_ name: String) throws {
  let theme = try Theme.resolve(ThemeStack(theme: name), installed: installed)
  #expect(theme.style("window.body").border == 5 && theme.style("window.grip").textSize == 22)
  #expect(theme.style("window.tab.widget").textSize == 16)
  var painter = Painter(theme: theme, fonts: Fonts(theme: theme, from: allFonts()),
                        cache: GlyphCache(coverageSize: 512, fieldSize: 64))
  let t = FrameTemplate(&painter, title: "Notes", focused: true)
  let c = WindowChrome(t, contentWidth: 200, contentHeight: 100)
  #expect(c.border == 5 && c.grip == 22 && c.closeBox.width == 16 && c.zoomBox.width == 16)
  // The tab: its text's line, and 1.4 borders (7) with its own line.
  #expect(c.tabHeight >= 24 && c.tabHeight <= 26)
  // No zoom box where the window can't zoom: a narrower tab.
  let fixed = WindowChrome(FrameTemplate(&painter, title: "Notes", focused: true, zoomable: false),
                           contentWidth: 200, contentHeight: 100)
  #expect(fixed.zoomBox.width == 0 && fixed.tabWidth < c.tabWidth)
}

@Test func theBorderLiesOutsideTheContentAndItsPixelsAreAtTheirOffsets() throws {
  let theme = try Theme.resolve(ThemeStack(theme: "platinum-indigo"), installed: installed)
  var painter = Painter(theme: theme, fonts: Fonts(theme: theme, from: allFonts()),
                        cache: GlyphCache(coverageSize: 512, fieldSize: 64))
  let s = Scene(width: 400, height: 300)
  s.decorations = Decorations(theme)
  let (w, _) = s.open(title: "Notes", width: 200, height: 100)
  _ = s.move(w.id, x: 60, y: 70)
  let c = WindowChrome(FrameTemplate(&painter, title: "Notes", focused: true), contentWidth: 200, contentHeight: 100)
  s.setChrome(w.id, c)
  let f = w.frame
  // The content starts below the tab and inside the border: the tab's height and the border from the frame's top.
  #expect(w.content.y == f.y + c.tabHeight + c.border && w.content.x == f.x + c.border)
  #expect(w.tab.maxY + c.border == w.content.y)
  var screen = [UInt32](repeating: 0, count: 400 * 300)
  screen.withUnsafeMutableBufferPointer { b in
    unsafe s.compose(Rect(x: 0, y: 0, width: 400, height: 300), into: b.baseAddress!, stride: 400) { _ in InlineArray(repeating: 0) }
  }
  func at(_ x: Int, _ y: Int) -> UInt32 { screen[y * 400 + x] & 0xFF_FFFF }
  let midY = w.content.y + 50
  let light = theme.color("bevel.light") & 0xFF_FFFF, chrome = theme.color("chrome") & 0xFF_FFFF
  let dark = theme.color("outline") & 0xFF_FFFF
  // Left border, from the outside: 5 rings, the second the light, the third the frame's own colour.
  #expect(at(f.x + 1, midY) == light && at(f.x + 2, midY) == chrome)
  // Right and bottom: the outermost pixel the darkest, then the frame's own colour at the third ring.
  #expect(at(f.maxX - 1, midY) == dark && at(f.maxX - 3, midY) == chrome)
  #expect(at(w.content.x + 50, f.maxY - 1) == dark && at(w.content.x + 50, f.maxY - 3) == chrome)
  // The corner's marks: a grip's length from the corner, across the border.
  let mark = at(f.maxX - 3, f.maxY - c.grip)
  #expect(mark != chrome && at(f.maxX - 3, f.maxY - c.grip - 3) == chrome)
  #expect(at(f.maxX - c.grip, f.maxY - 3) == mark)
}

/// The border's five rings are as wide on every side, counted from the outside, whatever the title (the tab's width moves
/// the right edge) and at a scale where a ring isn't a whole number of pixels: at 150%, 2, 1, 2, 1 and 2, the border's 8.
@Test(arguments: [(120, [1, 1, 1, 1, 1]), (150, [1, 2, 1, 1, 1]), (180, [2, 1, 2, 1, 2]), (240, [2, 2, 2, 2, 2])])
func theBordersRingsAreAsWideOnEverySide(_ scale: Int, _ rings: [Int]) throws {
  for name in ["platinum-indigo", "neon-tab"] {
    let theme = try Theme.resolve(ThemeStack(theme: name), installed: installed)
    var painter = Painter(theme: theme, fonts: Fonts(theme: theme, from: allFonts()),
                          cache: GlyphCache(coverageSize: 512, fieldSize: 64))
    for (title, zoomable) in [("scaled", true), ("sc", false), ("Notes", false), ("System log", true)] {
      let c = WindowChrome(FrameTemplate(&painter, title: title, focused: true, zoomable: zoomable, scale: scale),
                           contentWidth: 600, contentHeight: 300)
      // The border's outer edges in the image, and a row and a column clear of the tab and the corners.
      let left = c.margin, right = c.width - c.margin - 1, top = c.margin + c.tabHeight, bottom = c.height - c.margin - 1
      let row = top + 150, column = right - 150
      /// How many pixels of one colour follow another, `border` pixels in from an edge.
      func widths(_ at: (Int) -> Int) -> [Int] {
        var out: [Int] = [], last: UInt32?
        for i in 0..<c.border {
          let p = c.pixel(at(i))
          if p == last { out[out.count - 1] += 1 } else { out.append(1) }
          last = p
        }
        return out
      }
      #expect(widths { row * c.width + left + $0 } == rings, "\(name), \(title): the left")
      #expect(widths { row * c.width + right - $0 } == rings, "\(name), \(title): the right")
      #expect(widths { (top + $0) * c.width + column } == rings, "\(name), \(title): the top")
      #expect(widths { (bottom - $0) * c.width + column } == rings, "\(name), \(title): the bottom")
    }
  }
}
