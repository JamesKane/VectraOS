// SPDX-License-Identifier: BSD-3-Clause

// UIGPU's lowering (D193), on the host: the display list as the instances the shader reads. What the shader draws
// from them is the board's and Venus's to check (uigpu-test); here the bytes it is given are.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import GlyphAtlas
import OpenType
import Testing
import TextLayout
import UICore

import UIGPULowering

let heap = UILowering.Heap(coverage: 3, field: 4, image: 5, contrastStep: 12, fieldRange: 8)

/// The lowering's output for `list`: the instance bytes, and how many.
func lowered(_ list: DisplayList, width: Int = 200, height: Int = 100, clear: Bool = false, ground: UInt32 = 0x123456)
  -> (bytes: [UInt8], count: Int)
{
  var bytes = [UInt8](repeating: 0xEE, count: UILowering.bytes(quads: list.quads.count + 1))
  let count = bytes.withUnsafeMutableBytes { p in
    UILowering.lower(list, width: width, height: height, heap: heap, ground: ground, clear: clear,
                     into: p.baseAddress!, capacity: p.count)
  }
  return (bytes, count ?? -1)
}

extension Array where Element == UInt8 {
  func word(_ at: Int) -> UInt32 {
    UInt32(self[at]) | UInt32(self[at + 1]) << 8 | UInt32(self[at + 2]) << 16 | UInt32(self[at + 3]) << 24
  }
  func float(_ at: Int) -> Float { Float(bitPattern: word(at)) }
  func int(_ at: Int) -> Int { Int(Int32(bitPattern: word(at))) }
  /// The instance's clip.
  func clip(_ n: Int) -> [Int] {
    let at = UILowering.headerBytes + n * UILowering.instanceBytes + 64
    return (0..<4).map { int(at + 4 * $0) }
  }
  func ground(_ n: Int) -> UInt32 { word(UILowering.headerBytes + n * UILowering.instanceBytes + 60) }
}

func box(_ x: Float, _ y: Float, _ w: Float, _ h: Float, fill: UInt32 = 0xFF00_00FF) -> UIQuad {
  UIQuad(x: x, y: y, width: w, height: h, kind: UIQuad.shape, fill: fill)
}

func glyph(_ x: Float, _ y: Float, kind: UInt32 = UIQuad.coverageGlyph, w: UInt16 = 8, h: UInt16 = 10) -> UIQuad {
  UIQuad(x: x, y: y, width: Float(w), height: Float(h), kind: kind, fill: 0xFF11_2233, atlasX: 5, atlasY: 7,
         atlasWidth: w, atlasHeight: h)
}

@Test func theLayoutIsTheShadersOwn() {
  // The vertex shader's struct: a word a field, the atlas numbers a halfword each, the clip last.
  #expect(MemoryLayout<UIQuad>.size == 64)
  var list = DisplayList()
  list.append(UIQuad(x: 1.5, y: 2.5, width: 30, height: 40, kind: UIQuad.shape, fill: 0xFF11_2233, corner: 4,
                     cuts: UIQuad.cuts(topLeft: 3, bottomRight: 5), border: 2, stroke: 0x8044_5566, glow: 6,
                     glowColor: 0x4077_8899, scale: 7, atlasX: 0x1234, atlasY: 0x5678, atlasWidth: 0x9ABC,
                     atlasHeight: 0x0DEF))
  let (b, n) = lowered(list)
  #expect(n == 1)
  let at = UILowering.headerBytes
  #expect(b.float(at) == 1.5 && b.float(at + 4) == 2.5 && b.float(at + 8) == 30 && b.float(at + 12) == 40)
  #expect(b.float(at + 16) == 4 && b.float(at + 20) == 2 && b.float(at + 24) == 6 && b.float(at + 28) == 7)
  #expect(b.word(at + 32) == UIQuad.shape && b.word(at + 36) == 0xFF11_2233 && b.word(at + 40) == 0x8044_5566)
  #expect(b.word(at + 44) == 0x4077_8899)
  #expect(b.word(at + 48) == 0x5678_1234 && b.word(at + 52) == 0x0DEF_9ABC)
  #expect(b.word(at + 56) == UIQuad.cuts(topLeft: 3, bottomRight: 5))
  #expect(UILowering.instanceBytes == 80 && UILowering.headerBytes == 48)
}

@Test func theHeaderSaysWhatTheShaderNeeds() {
  let (b, _) = lowered(DisplayList(), width: 640, height: 480)
  #expect(b.float(0) == 640 && b.float(4) == 480)
  #expect(b.word(16) == 3 && b.word(20) == 4 && b.word(24) == 5 && b.word(28) == 12)
  #expect(b.float(32) == 8)
}

@Test func aClipIsFoundAsTheCPURendererFindsIt() {
  var list = DisplayList()
  list.append(box(0, 0, 10, 10))
  list.clip((x0: 10.4, y0: -5, x1: 50.5, y1: 1000))
  list.append(box(0, 0, 10, 10))
  list.clip(nil)
  list.append(box(0, 0, 10, 10))
  let (b, n) = lowered(list, width: 200, height: 100)
  #expect(n == 3)
  #expect(b.clip(0) == [0, 0, 200, 100])
  // Rounded to the nearest pixel, and within the target.
  #expect(b.clip(1) == [10, 0, 51, 100])
  // Not clipped: the whole target again (the CPU's infinities).
  #expect(b.clip(2) == [0, 0, 200, 100])
}

@Test func aClipThatLeavesNothingDrawsNothing() {
  var list = DisplayList()
  list.clip((x0: 20, y0: 20, x1: 20, y1: 40))
  list.append(box(0, 0, 100, 100))
  list.clip((x0: 30, y0: 30, x1: 20, y1: 40))
  list.append(box(0, 0, 100, 100))
  list.clip((x0: 300, y0: 0, x1: 400, y1: 50))
  list.append(box(0, 0, 100, 100))
  list.clip((x0: 0, y0: 0, x1: 10, y1: 10))
  list.append(box(0, 0, 100, 100))
  let (b, n) = lowered(list, width: 200, height: 100)
  #expect(n == 1)
  #expect(b.clip(0) == [0, 0, 10, 10])
}

@Test func aClipChangedAtTheSameQuadReplacesTheLast() {
  var list = DisplayList()
  list.clip((x0: 0, y0: 0, x1: 5, y1: 5))
  list.clip((x0: 1, y0: 2, x1: 30, y1: 40))
  list.append(box(0, 0, 100, 100))
  let (b, _) = lowered(list)
  #expect(b.clip(0) == [1, 2, 30, 40])
}

@Test func quadsTheRendererSkipsAreLeftOut() {
  var list = DisplayList()
  var unknown = box(0, 0, 10, 10)
  unknown.kind = 77
  list.append(unknown)
  list.append(glyph(0, 0, w: 0, h: 5))
  list.append(glyph(0, 0, kind: UIQuad.fieldGlyph, w: 1, h: 20))
  list.append(glyph(0, 0, kind: UIQuad.coverageGlyph))
  list.append(UIQuad(x: 0, y: 0, width: 0, height: 0, kind: UIQuad.image, fill: 0xFFFF_FFFF))
  list.append(box(0, 0, 10, 10))
  let (b, n) = lowered(list)
  #expect(n == 2)
  #expect(b.word(UILowering.headerBytes + 32) == UIQuad.coverageGlyph)
  #expect(b.word(UILowering.headerBytes + UILowering.instanceBytes + 32) == UIQuad.shape)
}

@Test func theWindowIsFilledFirstWhenAsked() {
  var list = DisplayList()
  list.append(box(5, 5, 10, 10))
  let (b, n) = lowered(list, width: 64, height: 48, clear: true, ground: 0xA1B2C3)
  #expect(n == 2)
  let at = UILowering.headerBytes
  #expect(b.word(at + 32) == UIQuad.shape && b.word(at + 36) == 0xFFA1_B2C3)
  #expect(b.float(at + 8) == 64 && b.float(at + 12) == 48)
  #expect(b.clip(0) == [0, 0, 64, 48])
  #expect(b.float(at + UILowering.instanceBytes) == 5)
}

@Test func aGlyphsGroundIsTheOpaqueShapeUnderItsCentre() {
  var list = DisplayList()
  list.append(box(0, 0, 100, 100, fill: 0xFF10_2030))  // 0: the window's panel
  list.append(box(20, 20, 40, 40, fill: 0xFFAA_BBCC))  // 1: a button, under the first glyph
  list.append(glyph(30, 30))  // 2: over the button
  list.append(glyph(70, 70))  // 3: over the panel only
  list.append(box(70, 70, 30, 30, fill: 0x80FF_FFFF))  // 4: translucent, which is no ground
  list.append(glyph(75, 75))  // 5
  list.append(glyph(150, 50))  // 6: over nothing
  let (b, n) = lowered(list, width: 200, height: 100, ground: 0xDEADBE)
  #expect(n == 7)
  #expect(b.ground(2) == 0xAABBCC)
  #expect(b.ground(3) == 0x102030)
  #expect(b.ground(5) == 0x102030)
  #expect(b.ground(6) == 0xDEADBE)
  // A shape is given none.
  #expect(b.ground(1) == 0)
}

@Test func aGlyphLooksBackOnlyASetNumberOfQuads() {
  var list = DisplayList()
  list.append(box(0, 0, 100, 100, fill: 0xFF10_2030))
  for _ in 0..<UILowering.lookBack { list.append(box(500, 500, 1, 1)) }
  list.append(glyph(30, 30))
  let (b, n) = lowered(list, width: 600, height: 600, ground: 0xDEADBE)
  #expect(b.ground(n - 1) == 0xDEADBE)
}

@Test func aBufferTooSmallIsRefused() {
  var list = DisplayList()
  for _ in 0..<4 { list.append(box(0, 0, 4, 4)) }
  var bytes = [UInt8](repeating: 0, count: UILowering.bytes(quads: 4))  // room for four, and not the window's fifth
  let n = bytes.withUnsafeMutableBytes { p in
    UILowering.lower(list, width: 10, height: 10, heap: heap, ground: 0, into: p.baseAddress!, capacity: p.count)
  }
  #expect(n == nil)
}

// MARK: A real frame

let repository: String = {
  var path = #filePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
  path.removeLast(4)  // ui/gpu/tests/LoweringTests.swift
  return path.joined(separator: "/")
}()

/// A shipped theme, from the tree.
func shipped(_ name: String) -> Theme {
  let installed = { (n: String) -> [UInt8]? in
    (try? Data(contentsOf: URL(filePath: "\(repository)/ui/theme/themes/\(n)"))).map { [UInt8]($0) }
  }
  do { return try Theme.resolve(ThemeStack(theme: name), installed: installed) } catch { fatalError(error.text) }
}

func archivo() throws -> Fonts {
  var fonts = Fonts()
  for (path, role, weight) in [("archivo/ArchivoExpanded-ExtraBold.ttf", FontRole.display, 800),
                               ("archivo/Archivo-Regular.ttf", .body, 400),
                               ("archivo/ArchivoSemiCondensed-SemiBold.ttf", .ui, 600),
                               ("archivo/ArchivoSemiCondensed-Bold.ttf", .ui, 700),
                               ("archivo/ArchivoSemiCondensed-ExtraBold.ttf", .ui, 800),
                               ("ibm-plex-mono/IBMPlexMono-Regular.ttf", .mono, 400),
                               ("ibm-plex-mono/IBMPlexMono-Medium.ttf", .mono, 500)] {
    let data = try #require(try? Data(contentsOf: URL(filePath: "\(repository)/data/fonts/\(path)")))
    fonts.add(try Font([UInt8](data)), role: role, weight: weight)
  }
  return fonts
}

/// The kit frame, a whole one, lowered: every quad the CPU renderer draws is an instance, its clip within the target,
/// and the glyphs' grounds are colours the frame holds.
@Test func theKitFrameLowers() throws {
  var p = Painter(theme: shipped("platinum-indigo"), fonts: try archivo(), scale: 1, cache: GlyphCache())
  KitFrame.draw(&p)
  let w = Int(KitFrame.width), h = Int(KitFrame.height)
  let list = p.list
  #expect(list.quads.count > 100)
  let (b, n) = lowered(list, width: w, height: h, clear: true, ground: p.theme.color("chrome") & 0xFF_FFFF)
  #expect(n >= list.quads.count / 2 && n <= list.quads.count + 1)
  var glyphs = 0
  for i in 0..<n {
    let c = b.clip(i)
    #expect(c[0] >= 0 && c[1] >= 0 && c[2] <= w && c[3] <= h && c[0] < c[2] && c[1] < c[3])
    let at = UILowering.headerBytes + i * UILowering.instanceBytes
    let kind = b.word(at + 32)
    if kind == UIQuad.coverageGlyph || kind == UIQuad.fieldGlyph {
      glyphs += 1
      #expect(b.ground(i) >> 24 == 0, "a ground is 0x00RRGGBB")
    }
  }
  #expect(glyphs > 20)
  // The text on the first (focused) window's menu bar and on the buttons are over shapes the frame draws.
  let chrome = p.theme.color("chrome") & 0xFF_FFFF
  var overShapes = 0
  for i in 0..<n where b.word(UILowering.headerBytes + i * UILowering.instanceBytes + 32) == UIQuad.coverageGlyph {
    if b.ground(i) != chrome { overShapes += 1 }
  }
  #expect(overShapes > 5)
}
