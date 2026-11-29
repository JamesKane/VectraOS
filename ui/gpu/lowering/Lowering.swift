// SPDX-License-Identifier: BSD-3-Clause

// UIGPU's lowering (D193): UICore's display list as the instances the GPU's shader draws, and nothing else. It is
// the part of UIGPU that needs no GPU, so it is tested on the host.
//
// An instance is 80 bytes: the quad's own 64 (UIQuad's layout, which UICore's tests pin), then the clip it is drawn
// within as whole pixels, found as the CPU renderer finds it (Render.swift's `draw`: a clip's rectangle in pixels,
// rounded, and within the target); the quad's `pad0` carries the ground under a glyph (below). Before the instances
// is a header of 48 bytes: the target's size, the heap indices of the atlases and the text contrast's step, and the
// distance fields' range. The shader reads one draw's worth from one root pointer (shaders/ui.vert).
//
// What the lowering decides, which the CPU renderer decides by looking at the pixels beneath:
//  - a quad whose clip is empty, of a kind the renderer skips, or of a glyph with no pixels, is left out;
//  - the direction of a glyph's contrast (light(2)'s `overText`: ink darker than its ground draws thinner in light,
//    so its coverage is raised, and lighter ink's is lowered) is chosen by the CPU from each pixel under the glyph,
//    which a blender can't read. The lowering finds the ground instead: the fill of the latest opaque shape before
//    the glyph in the list that holds the glyph's centre, or `ground` (the window's colour) if none does, looking
//    back at most `lookBack` quads.

import UICore

public enum UILowering {
  public static let instanceBytes = 80
  public static let headerBytes = 48
  /// How many quads before a glyph are looked at for its ground.
  public static let lookBack = 64

  /// What the shader needs besides the instances.
  public struct Heap: Equatable, Sendable {
    /// Heap indices of the coverage atlas, the distance fields' and the colour images'.
    public var coverage: UInt32
    public var field: UInt32
    public var image: UInt32
    /// The text contrast's step (0 to 20).
    public var contrastStep: UInt32
    /// The distance fields' range in texels (`GlyphCache.fieldRange`).
    public var fieldRange: Float

    public init(coverage: UInt32, field: UInt32, image: UInt32, contrastStep: UInt32, fieldRange: Float) {
      self.coverage = coverage
      self.field = field
      self.image = image
      self.contrastStep = contrastStep
      self.fieldRange = fieldRange
    }
  }

  /// The bytes `lower` needs for up to `quads` instances.
  public static func bytes(quads: Int) -> Int { headerBytes + quads * instanceBytes }

  /// A clip's coordinate in pixels, as the CPU renderer's `px`: rounded, within [0, limit].
  static func pixel(_ v: Float, _ limit: Int) -> Int { v <= 0 ? 0 : v >= Float(limit) ? limit : Int(v + 0.5) }

  /// Whether a quad of this kind is one the renderer draws.
  static func drawn(_ kind: UInt32) -> Bool {
    switch kind {
    case UIQuad.shape, UIQuad.coverageGlyph, UIQuad.fieldGlyph, UIQuad.image, UIQuad.gradient, UIQuad.bevel,
      UIQuad.stripes, UIQuad.checks, UIQuad.dots:
      return true
    default:
      return false
    }
  }

  /// The ground under a glyph's centre, as `lowering`'s header says: nil if the list shows none.
  static func ground(_ quads: [UIQuad], before i: Int) -> UInt32? {
    let q = quads[i]
    let w = q.kind == UIQuad.coverageGlyph ? Float(q.atlasWidth) : q.width
    let h = q.kind == UIQuad.coverageGlyph ? Float(q.atlasHeight) : q.height
    let cx = q.x + w / 2, cy = q.y + h / 2
    var k = i - 1
    let stop = max(i - lookBack, 0)
    while k >= stop {
      let s = quads[k]
      if s.kind == UIQuad.shape, s.fill >> 24 == 255, cx >= s.x, cx < s.x + s.width, cy >= s.y, cy < s.y + s.height {
        return s.fill & 0xFF_FFFF
      }
      k -= 1
    }
    return nil
  }

  /// A quad's 64 bytes where the shader reads them (the layout `UIQuad` documents: a field a word, the four atlas
  /// numbers a halfword each), with the ground in the last word.
  static func store(_ q: UIQuad, ground: UInt32, at p: UnsafeMutableRawPointer) {
    unsafe p.storeBytes(of: q.x, toByteOffset: 0, as: Float.self)
    unsafe p.storeBytes(of: q.y, toByteOffset: 4, as: Float.self)
    unsafe p.storeBytes(of: q.width, toByteOffset: 8, as: Float.self)
    unsafe p.storeBytes(of: q.height, toByteOffset: 12, as: Float.self)
    unsafe p.storeBytes(of: q.corner, toByteOffset: 16, as: Float.self)
    unsafe p.storeBytes(of: q.border, toByteOffset: 20, as: Float.self)
    unsafe p.storeBytes(of: q.glow, toByteOffset: 24, as: Float.self)
    unsafe p.storeBytes(of: q.scale, toByteOffset: 28, as: Float.self)
    unsafe p.storeBytes(of: q.kind, toByteOffset: 32, as: UInt32.self)
    unsafe p.storeBytes(of: q.fill, toByteOffset: 36, as: UInt32.self)
    unsafe p.storeBytes(of: q.stroke, toByteOffset: 40, as: UInt32.self)
    unsafe p.storeBytes(of: q.glowColor, toByteOffset: 44, as: UInt32.self)
    unsafe p.storeBytes(of: q.atlasX, toByteOffset: 48, as: UInt16.self)
    unsafe p.storeBytes(of: q.atlasY, toByteOffset: 50, as: UInt16.self)
    unsafe p.storeBytes(of: q.atlasWidth, toByteOffset: 52, as: UInt16.self)
    unsafe p.storeBytes(of: q.atlasHeight, toByteOffset: 54, as: UInt16.self)
    unsafe p.storeBytes(of: q.cuts, toByteOffset: 56, as: UInt32.self)
    unsafe p.storeBytes(of: ground, toByteOffset: 60, as: UInt32.self)
  }

  /// An instance's clip, after its quad.
  static func stamp(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, at p: UnsafeMutableRawPointer) {
    unsafe p.storeBytes(of: Int32(x0), toByteOffset: 64, as: Int32.self)
    unsafe p.storeBytes(of: Int32(y0), toByteOffset: 68, as: Int32.self)
    unsafe p.storeBytes(of: Int32(x1), toByteOffset: 72, as: Int32.self)
    unsafe p.storeBytes(of: Int32(y1), toByteOffset: 76, as: Int32.self)
  }

  /// Writes `list`, for a target of `width` by `height` pixels, into `buffer` (`capacity` bytes): the header, then an
  /// instance for each quad that draws, in order; with `clear`, the first is the window's `ground` filling the whole
  /// target, which is also the colour under text that no shape in the list lies under. Returns the instances written,
  /// or nil if `buffer` is too small for the list's quads and that one.
  public static func lower(_ list: DisplayList, width: Int, height: Int, heap: Heap, ground window: UInt32,
                           clear: Bool = true, into buffer: UnsafeMutableRawPointer, capacity: Int) -> Int?
  {
    let quads = list.quads
    guard bytes(quads: quads.count + 1) <= capacity else { return nil }
    unsafe buffer.storeBytes(of: Float(width), toByteOffset: 0, as: Float.self)
    unsafe buffer.storeBytes(of: Float(height), toByteOffset: 4, as: Float.self)
    unsafe buffer.storeBytes(of: 0, toByteOffset: 8, as: Float.self)
    unsafe buffer.storeBytes(of: 0, toByteOffset: 12, as: Float.self)
    unsafe buffer.storeBytes(of: heap.coverage, toByteOffset: 16, as: UInt32.self)
    unsafe buffer.storeBytes(of: heap.field, toByteOffset: 20, as: UInt32.self)
    unsafe buffer.storeBytes(of: heap.image, toByteOffset: 24, as: UInt32.self)
    unsafe buffer.storeBytes(of: heap.contrastStep, toByteOffset: 28, as: UInt32.self)
    unsafe buffer.storeBytes(of: heap.fieldRange, toByteOffset: 32, as: Float.self)
    unsafe buffer.storeBytes(of: 0, toByteOffset: 36, as: Float.self)
    unsafe buffer.storeBytes(of: 0, toByteOffset: 40, as: Float.self)
    unsafe buffer.storeBytes(of: 0, toByteOffset: 44, as: Float.self)
    var count = 0
    // The window's colour first, as the CPU path fills its buffer before it draws the list (an opaque shape the
    // size of the target, drawn whole).
    if clear {
      let bottom = UIQuad(x: 0, y: 0, width: Float(width), height: Float(height), kind: UIQuad.shape,
                          fill: 0xFF00_0000 | window & 0xFF_FFFF)
      unsafe store(bottom, ground: 0, at: buffer + headerBytes)
      unsafe stamp(0, 0, width, height, at: buffer + headerBytes)
      count = 1
    }
    var c = 0
    var clip = (x0: 0, y0: 0, x1: width, y1: height)
    for (i, q) in quads.enumerated() {
      while c < list.clips.count && list.clips[c].first <= i {
        let r = list.clips[c]
        clip = (pixel(r.x0, width), pixel(r.y0, height), pixel(r.x1, width), pixel(r.y1, height))
        c += 1
      }
      guard clip.x0 < clip.x1, clip.y0 < clip.y1, drawn(q.kind) else { continue }
      if q.kind == UIQuad.coverageGlyph && (q.atlasWidth == 0 || q.atlasHeight == 0) { continue }
      if q.kind == UIQuad.fieldGlyph && (q.atlasWidth <= 1 || q.atlasHeight <= 1) { continue }
      if q.kind == UIQuad.image && (q.atlasWidth == 0 || q.atlasHeight == 0) { continue }
      let at = headerBytes + count * instanceBytes
      unsafe store(q, ground: q.isGlyph ? ground(quads, before: i) ?? window & 0xFF_FFFF : 0, at: buffer + at)
      unsafe stamp(clip.x0, clip.y0, clip.x1, clip.y1, at: buffer + at)
      count += 1
    }
    return count
  }
}
