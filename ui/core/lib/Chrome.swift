// SPDX-License-Identifier: BSD-3-Clause

// Drawing the storyboard's pieces (M6i): a Painter puts text and shapes in
// a display list in logical pixels at a display scale, text in CSS's line
// box (half the leading above the font's ascent), uppercased and spaced as
// its style says; Chrome draws the shell storyboard's elements with it
// (docs/design/shell-storyboard.html): a window (the neon tab with Be's
// close box at its left and zoom box at its right, over a framed body,
// the bottom right cut, glowing when focused), the Deskbar, tables,
// status lines, buttons and chips.

import GlyphAtlas
import Light
import OpenType
import Shape
import TDUnicode
import TextLayout

/// A typeface: a font at a weight, and the number the glyph cache knows
/// it by.
public struct Face: Sendable {
  public let font: Font
  public let id: UInt32
  public let weight: Int
  let setter: Typesetter

  public init(_ font: Font, id: UInt32, weight: Int) {
    self.font = font
    self.id = id
    self.weight = weight
    setter = Typesetter(font)
  }
}

/// An icon of the sheet, in its kind's colour and its emblem's (0: none).
public struct IconRef: Sendable {
  public var name: String
  public var color: UInt32
  public var emblem: UInt32
  /// An icon of its own, from an icon file (`IconShape(file:)`), which `name` then only labels, and the number
  /// that names it in the atlas (`ImageCache.icon`): a new number for a changed file.
  public var shape: IconShape? = nil
  public var shapeID: UInt32 = 0
  public init(_ name: String, color: UInt32, emblem: UInt32 = 0) {
    self.name = name
    self.color = color
    self.emblem = emblem
  }
  public init(_ name: String, shape: IconShape, id: UInt32, color: UInt32, emblem: UInt32 = 0) {
    self.init(name, color: color, emblem: emblem)
    self.shape = shape
    shapeID = id
  }
}

/// The typefaces a theme's roles are set in.
public struct Fonts: Sendable {
  var faces: [(role: FontRole, face: Face)] = []

  public init() {}

  /// The faces `theme`'s typefaces name, chosen from `candidates`: for each
  /// role, the faces of its family (the family's own name, or the family's
  /// name with a width after it: "Archivo SemiCondensed") at the width
  /// nearest the typeface's, every weight of them. A role whose family
  /// isn't among them has the base theme's, or falls back (`stack`).
  /// `own` are the faces that came with the theme: a family in them is
  /// theirs, whatever `candidates` has by that name.
  public init(theme: Theme, own: [Font] = [], from candidates: [Font]) {
    for role in [FontRole.display, .body, .mono, .ui] {
      var t = theme.typeface(role)
      var family = Fonts.faces(of: t, own)
      if family.isEmpty { family = Fonts.faces(of: t, candidates) }
      if family.isEmpty {
        t = Theme.base.typeface(role)
        family = Fonts.faces(of: t, candidates)
      }
      var width: Int? = nil
      for f in family where width.map({ abs(f.metrics.width - t.width) < abs($0 - t.width) }) ?? true {
        width = f.metrics.width
      }
      for f in family where f.metrics.width == width { add(f, role: role, weight: f.metrics.weight) }
    }
  }

  static func faces(of t: Typeface, _ fonts: [Font]) -> [Font] {
    fonts.filter { f in f.familyName.map { t.isFamily($0) } ?? false }
  }

  /// Whether `role` has a face of its own.
  public func has(_ role: FontRole) -> Bool { faces.contains { $0.role == role } }

  public mutating func add(_ font: Font, role: FontRole, weight: Int) {
    faces.append((role, Face(font, id: UInt32(faces.count + 1), weight: weight)))
  }

  /// The role's face at the weight, or its nearest weight (or any face).
  public func face(_ role: FontRole, _ weight: Int) -> Face? {
    // (A loop, no arrays: drawn for every glyph of a terminal's grid, M6m.)
    var best: Face? = nil
    for f in faces where f.role == role {
      if best.map({ abs(f.face.weight - weight) < abs($0.weight - weight) }) ?? true { best = f.face }
    }
    if best != nil { return best }
    for f in faces where best.map({ abs(f.face.weight - weight) < abs($0.weight - weight) }) ?? true { best = f.face }
    return best
  }

  /// The faces a character missing from the role's face is looked for in,
  /// in order: the storyboard's font stacks (display falls back to ui),
  /// then the body face where they say system-ui, then the rest.
  func stack(_ role: FontRole, _ weight: Int) -> [Face] {
    var roles: [FontRole] = [role]
    if role == .display { roles.append(.ui) }
    for r in [FontRole.body, .ui, .display, .mono] where !roles.contains(r) { roles.append(r) }
    var out: [Face] = []
    for r in roles where faces.contains(where: { $0.role == r }) {
      if let f = face(r, weight) { out.append(f) }
    }
    return out
  }
}

public struct Painter: Sendable {
  public var list = DisplayList()
  public var cache: GlyphCache
  /// Pictures and icons, drawn at the sizes shown.
  public var images = ImageCache()
  /// Lines shaped before (M6m): drawn again without shaping.
  let textBox = TextCacheBox()
  var texts: TextCache {
    get { textBox.cache }
    nonmutating _modify { yield &textBox.cache }
  }
  public let theme: Theme
  public let fonts: Fonts
  /// Pixels a logical pixel.
  public var scale: Float

  public init(theme: Theme, fonts: Fonts, scale: Float = 1, cache: GlyphCache = GlyphCache()) {
    self.theme = theme
    self.fonts = fonts
    self.scale = scale
    self.cache = cache
  }

  /// A box in logical pixels, in device pixels, its edges on whole
  /// pixels (theming.md §5.2); a box with any size keeps at least one.
  public func snapped(_ x: Float, _ y: Float, _ width: Float, _ height: Float)
    -> (x: Float, y: Float, width: Float, height: Float)
  {
    func whole(_ v: Float) -> Float { ImageCache.floor(v * scale + 0.5) }
    let x0 = whole(x), y0 = whole(y)
    var x1 = whole(x + width), y1 = whole(y + height)
    if width > 0 && x1 <= x0 { x1 = x0 + 1 }
    if height > 0 && y1 <= y0 { y1 = y0 + 1 }
    return (x0, y0, x1 - x0, y1 - y0)
  }

  /// A border's or a bevel's width in whole device pixels, at least one:
  /// one crisp pixel at 100%, two at 200%, never a blurred 1.5.
  public func hairline(_ width: Float) -> Float { width > 0 ? max(1, ImageCache.floor(width * scale + 0.5)) : 0 }

  /// A shape, in logical pixels, snapped to device pixels: its shadows,
  /// its fill and glow, its gradients and patterns, its border over them,
  /// then its bevels inside the border, in their own colours, or the
  /// theme's `bevel.light` and `bevel.dark`.
  public mutating func shape(_ x: Float, _ y: Float, _ width: Float, _ height: Float, _ style: Style) {
    let box = snapped(x, y, width, height)
    var s = style
    s.border = hairline(style.border)
    s.radius *= scale
    s.glow *= scale
    if s.cuts != 0 {
      let q = UIQuad(x: 0, y: 0, width: 0, height: 0, kind: 0, fill: 0, cuts: s.cuts)
      s.cuts = UIQuad.cuts(topLeft: q.cut(0) * scale, topRight: q.cut(1) * scale, bottomRight: q.cut(2) * scale,
                           bottomLeft: q.cut(3) * scale)
    }
    guard !style.materials.isEmpty else {
      list.append(shape: box.x, box.y, box.width, box.height, style: s)
      return
    }
    func area(_ kind: UInt32, _ b: (x: Float, y: Float, width: Float, height: Float), fill: UInt32, stroke: UInt32,
              border: Float = 0, angle: Float = 0, inset: Float = 0)
    {
      list.append(UIQuad(x: b.x + inset, y: b.y + inset, width: b.width - 2 * inset, height: b.height - 2 * inset,
                         kind: kind, fill: fill, corner: max(0, s.radius - inset), cuts: s.cuts, border: border,
                         stroke: stroke, scale: angle))
    }
    var gradient = false
    for m in style.materials {
      if case .gradient = m { gradient = true }
      // A shadow: the shape offset, solid, or blurred as a glow.
      guard case .shadow(let color, let dx, let dy, let blur) = m else { continue }
      var shade = Style(ink: 0)
      shade.radius = s.radius
      shade.cuts = s.cuts
      if blur > 0 {
        shade.glow = blur * scale
        shade.glowColor = color
      } else {
        shade.fill = color
      }
      let o = snapped(x + dx, y + dy, width, height)
      list.append(shape: o.x, o.y, o.width, o.height, style: shade)
    }
    var ground = s
    ground.border = 0
    if gradient { ground.fill = 0 }
    if ground.fill >> 24 != 0 || (ground.glow > 0 && ground.glowColor >> 24 != 0) {
      list.append(shape: box.x, box.y, box.width, box.height, style: ground)
    }
    for m in style.materials {
      switch m {
      case .gradient(let from, let to, let angle):
        area(UIQuad.gradient, box, fill: from, stroke: to, angle: angle)
      case .pattern(let kind, let a, let b, let pitch):
        let k = kind == .stripes ? UIQuad.stripes : kind == .checks ? UIQuad.checks : UIQuad.dots
        // A period of whole pixels, even, so each half is whole too.
        area(k, box, fill: a, stroke: b, border: 2 * max(1, ImageCache.floor(pitch * scale / 2 + 0.5)))
      default: break
      }
    }
    // The border alone: its colour, clear inside.
    if s.border > 0 && s.stroke >> 24 != 0 {
      var edge = s
      edge.fill = s.stroke & 0xFF_FFFF
      edge.glow = 0
      list.append(shape: box.x, box.y, box.width, box.height, style: edge)
    }
    var inset = s.border
    for case .bevel(let kind, let own, let ownDark, let w) in style.materials {
      let light = own != 0 ? own : theme.color("bevel.light"), dark = ownDark != 0 ? ownDark : theme.color("bevel.dark")
      let band = hairline(w)
      // Raised is lit where it faces the light; inset the other way; a
      // groove is inset outside and raised within.
      for lit in kind == .raised ? [true] : kind == .inset ? [false] : [false, true] {
        area(UIQuad.bevel, box, fill: lit ? light : dark, stroke: lit ? dark : light, border: band, inset: inset)
        inset += band
      }
    }
  }

  /// A filled rectangle (a rule, a bar), in logical pixels, snapped to
  /// device pixels.
  public mutating func fill(_ x: Float, _ y: Float, _ width: Float, _ height: Float, _ color: UInt32) {
    guard color >> 24 != 0 else { return }
    let b = snapped(x, y, width, height)
    list.append(UIQuad(x: b.x, y: b.y, width: b.width, height: b.height, kind: UIQuad.shape, fill: color))
  }

  func scalars(_ s: String, _ style: Style) -> [UInt32] {
    let v = s.unicodeScalars.map { $0.value }
    return style.uppercase ? CaseMapping.uppercase(v) : v
  }

  /// Runs of text by the face that has their characters: the style's
  /// role's, and for a grapheme cluster it lacks, the first face of its
  /// stack that has it (as a browser falls back through a font stack).
  func runs(_ text: [UInt32], _ style: Style) -> [(range: Range<Int>, face: Face)] {
    let faces = fonts.stack(style.font, style.weight)
    guard let primary = faces.first else { return [] }
    // Characters no face draws a glyph for: controls, joiners, selectors.
    func has(_ f: Face, _ c: UInt32) -> Bool {
      c < 0x20 || (c >= 0x200B && c <= 0x200F) || (c >= 0xFE00 && c <= 0xFE0F) || f.font.glyph(for: c) != 0
    }
    if text.allSatisfy({ has(primary, $0) }) { return [(0..<text.count, primary)] }
    var out: [(range: Range<Int>, face: Face)] = []
    var start = 0
    for b in Segmentation.graphemeBoundaries(text) where b > start {
      let cluster = start..<b
      let face = faces.first { f in cluster.allSatisfy { has(f, text[$0]) } } ?? primary
      if let last = out.last, last.face.id == face.id {
        out[out.count - 1].range = last.range.lowerBound..<b
      } else {
        out.append((cluster, face))
      }
      start = b
    }
    return out
  }

  /// A line of text's width, in logical pixels.
  public func measure(_ s: String, _ style: Style) -> Float {
    let text = scalars(s, style)
    return measure(scalars: text, style)
  }

  /// A line of scalars' width, in logical pixels (already in the style's
  /// case).
  func measure(scalars text: [UInt32], _ style: Style) -> Float {
    // Kept (M6m): measured once.
    let k = textKey(1, style), h = TextCache.hash(text, k)
    if let e = texts.lookup(text, k, h) { return texts.entries[e].width }
    let w = measured(text, style)
    let e = texts.insert(text, k, h)
    texts.entries[e].width = w
    return w
  }

  func measured(_ text: [UInt32], _ style: Style) -> Float {
    let size = Double(style.textSize)
    var width: Float = 0
    let runs = runs(text, style)
    for (n, r) in runs.enumerated() {
      let p = r.face.setter.set(Array(text[r.range]), size: size, width: .infinity,
                                tracking: Double(style.tracking) * size)
      // A run's trailing spaces count where another run follows.
      width += Float(n + 1 < runs.count ? p.advance : p.lines.first?.width ?? 0)
    }
    return width + (text.isEmpty ? 0 : style.tracking * style.textSize)
  }

  /// A line of text in its style, its line box's top left at (x, y) in
  /// logical pixels, in `color` (the style's ink if 0); its width. A
  /// fallback face's run sits on the style's face's baseline.
  @discardableResult
  public mutating func text(_ s: String, _ x: Float, _ y: Float, _ style: Style, color: UInt32 = 0) -> Float {
    guard !s.isEmpty else { return 0 }
    return cachedText(s.unicodeScalars.lazy.map { $0.value }, x, y, style, color: color) {
      let v = s.unicodeScalars.map { $0.value }
      return style.uppercase ? CaseMapping.uppercase(v) : v
    }
  }

  /// A line of scalars, as `text` draws a string (M6m: the editor's lines,
  /// no String made).
  @discardableResult
  public mutating func text(scalars: [UInt32], _ x: Float, _ y: Float, _ style: Style, color: UInt32 = 0) -> Float {
    guard !scalars.isEmpty else { return 0 }
    return cachedText(scalars, x, y, style, color: color) {
      style.uppercase ? CaseMapping.uppercase(scalars) : scalars
    }
  }

  /// One character's glyph, its line box's top left at (x, y) (logical
  /// pixels), from the glyph cache with no shaping (M6m: a terminal's
  /// cells, each in its own place): the style's face, or the first of its
  /// stack that has it. Nothing is allocated once the glyph is cached.
  public mutating func glyph(_ scalar: UInt32, _ x: Float, _ y: Float, _ style: Style, color: UInt32 = 0) {
    guard let primary = fonts.face(style.font, style.weight) else { return }
    var face = primary
    if primary.font.glyph(for: scalar) == 0 {
      for f in fonts.stack(style.font, style.weight) where f.font.glyph(for: scalar) != 0 {
        face = f
        break
      }
    }
    let g = face.font.glyph(for: scalar)
    guard g != 0 else { return }
    let m = primary.font.metrics
    let size = Double(style.textSize * scale)
    let content = Double(m.ascender - m.descender) * size / Double(m.unitsPerEm)
    let halfLeading = (Double(style.lineHeight) * size - content) / 2
    let baseline = Double(y * scale) + halfLeading + Double(m.ascender) * size / Double(m.unitsPerEm)
    list.append(glyph: Int(g), x: Double(x * scale), y: baseline, size: size,
                color: color != 0 ? color : style.ink, font: face.font, fontID: face.id, cache: &cache)
  }

  /// A style's face, metrics and size resolved once for a grid's many
  /// glyphs (M6m: a terminal draws each cell's).
  public struct GridFace: Sendable {
    let face: Face
    let size: Double
    /// From a line box's top to its baseline, in pixels.
    let baseline: Double
    let ink: UInt32
  }

  public func gridFace(_ style: Style) -> GridFace? {
    guard let primary = fonts.face(style.font, style.weight) else { return nil }
    let m = primary.font.metrics
    let size = Double(style.textSize * scale)
    let content = Double(m.ascender - m.descender) * size / Double(m.unitsPerEm)
    let halfLeading = (Double(style.lineHeight) * size - content) / 2
    return GridFace(face: primary, size: size, baseline: halfLeading + Double(m.ascender) * size / Double(m.unitsPerEm),
                    ink: style.ink)
  }

  /// One character's glyph in a resolved face (gridFace), its line box's
  /// top left at (x, y) in logical pixels; one the face lacks is drawn by
  /// `glyph(_:_:_:_:color:)`, through the style's stack.
  public mutating func glyph(_ scalar: UInt32, _ x: Float, _ y: Float, _ g: borrowing GridFace, _ style: Style,
                             color: UInt32 = 0)
  {
    let id = g.face.font.glyph(for: scalar)
    guard id != 0 else {
      glyph(scalar, x, y, style, color: color)
      return
    }
    list.append(glyph: id, x: Double(x * scale), y: Double(y * scale) + g.baseline, size: g.size,
                color: color != 0 ? color : g.ink, font: g.face.font, fontID: g.face.id, cache: &cache)
  }

  /// Drawn from the text cache (TextCache.swift), or shaped and kept.
  mutating func cachedText<C: Collection<UInt32>>(_ key: C, _ x: Float, _ y: Float, _ style: Style, color: UInt32,
                                                  _ make: () -> [UInt32]) -> Float
  {
    let px = x * scale, py = y * scale
    let k = textKey(0, style, x: px, y: py), h = TextCache.hash(key, k)
    let ox = wholeBelow(px), oy = wholeBelow(py)
    let ink = color != 0 ? color : style.ink
    if let e = texts.lookup(key, k, h), texts.entries[e].generation == generation {
      for var q in texts.entries[e].quads {
        q.x += ox
        q.y += oy
        q.fill = ink
        list.append(q)
      }
      return texts.entries[e].width
    }
    let start = list.quads.count
    let width = shaped(make(), x, y, style, color: color)
    let e = texts.insert(key, k, h)
    for i in start..<list.quads.count {
      var q = list.quads[i]
      q.x -= ox
      q.y -= oy
      texts.entries[e].quads.append(q)
    }
    texts.entries[e].width = width
    texts.entries[e].generation = generation
    return width
  }

  /// Shapes and draws a line (in the style's case already).
  mutating func shaped(_ text: [UInt32], _ x: Float, _ y: Float, _ style: Style, color: UInt32) -> Float {
    guard let face = fonts.face(style.font, style.weight), !text.isEmpty else { return 0 }
    let m = face.font.metrics
    let size = Double(style.textSize * scale)
    let content = Double(m.ascender - m.descender) * size / Double(m.unitsPerEm)
    let halfLeading = (Double(style.lineHeight) * size - content) / 2
    let baseline = Double(y * scale) + halfLeading + Double(m.ascender) * size / Double(m.unitsPerEm)
    var pen = Double(x * scale)
    let runs = runs(text, style)
    for (n, r) in runs.enumerated() {
      let fm = r.face.font.metrics
      let p = r.face.setter.set(Array(text[r.range]), size: size, width: .infinity, x: pen,
                                y: baseline - Double(fm.ascender) * size / Double(fm.unitsPerEm),
                                tracking: Double(style.tracking) * size)
      list.append(p, size: size, color: color != 0 ? color : style.ink, font: r.face.font, fontID: r.face.id,
                  cache: &cache)
      pen += n + 1 < runs.count ? p.advance : p.lines.first?.width ?? 0
    }
    return Float(pen) / scale - x + style.tracking * style.textSize
  }

  /// The quads from here on clipped to a rectangle (logical pixels), or
  /// not (nil).
  public mutating func clip(_ r: Rect?) {
    list.clip(r.map { ($0.x * scale, $0.y * scale, ($0.x + $0.width) * scale, ($0.y + $0.height) * scale) })
  }

  /// Where a caret goes before each grapheme cluster of `text` and after
  /// the last, in logical pixels from the text's start: (scalar index,
  /// x) pairs.
  public func carets(_ text: [UInt32], _ style: Style) -> [(index: Int, x: Float)] {
    // Kept (M6m): a line's carets found once.
    let k = textKey(2, style), h = TextCache.hash(text, k)
    if let e = texts.lookup(text, k, h) { return texts.entries[e].carets }
    let out = caretsShaped(text, style)
    let e = texts.insert(text, k, h)
    texts.entries[e].carets.append(contentsOf: out)
    return out
  }

  func caretsShaped(_ text: [UInt32], _ style: Style) -> [(index: Int, x: Float)] {
    let bounds = Segmentation.graphemeBoundaries(text)
    guard !text.isEmpty else { return [(0, 0)] }
    let size = Double(style.textSize)
    // Each run's glyphs, placed after the runs before it.
    var glyphs: [(cluster: Int, x: Float)] = []
    var width: Float = 0
    let runs = runs(text, style)
    for (n, r) in runs.enumerated() {
      let p = r.face.setter.set(Array(text[r.range]), size: size, width: .infinity,
                                tracking: Double(style.tracking) * size)
      for g in p.glyphs { glyphs.append((r.range.lowerBound + g.cluster, width + Float(g.x))) }
      width += Float(n + 1 < runs.count ? p.advance : p.lines.first?.width ?? 0)
    }
    var out: [(index: Int, x: Float)] = [(0, 0)]
    for b in bounds where b > 0 {
      if b >= text.count {
        out.append((text.count, width))
      } else if let g = glyphs.first(where: { $0.cluster >= b }) {
        out.append((b, g.x))
      } else {
        out.append((b, width))
      }
    }
    return out
  }

  /// A line box's height in a style, in logical pixels.
  public func lineHeight(_ style: Style) -> Float { style.textSize * style.lineHeight }

  /// From a line box's top to its baseline, in logical pixels.
  public func baseline(_ style: Style) -> Float {
    guard let face = fonts.face(style.font, style.weight) else { return lineHeight(style) }
    let m = face.font.metrics
    let em = style.textSize / Float(m.unitsPerEm)
    return (lineHeight(style) - Float(m.ascender - m.descender) * em) / 2 + Float(m.ascender) * em
  }

  /// An icon inline with a line of text (the storyboard's `.mi`: 1.35cqw,
  /// its bottom .3cqw below the baseline), at `x`, on the line whose box's
  /// top is `top`; the room it takes with its gap (.4cqw).
  @discardableResult
  public mutating func inlineIcon(_ icon: IconRef, _ x: Float, _ top: Float, _ style: Style) -> Float {
    let size = Theme.cqw(1.35)
    self.icon(icon.name, x, top + baseline(style) + Theme.cqw(0.3) - size, size: size, color: icon.color,
              emblem: icon.emblem)
    return size + Theme.cqw(0.4)
  }

  /// The theme's `text.contrast`: the curve its text's coverage takes.
  public var contrast: TextContrast {
    theme.number(knob: "text.contrast").map { TextContrast(Float($0)) } ?? .standard
  }

  /// The list drawn onto a canvas, its text at the theme's contrast.
  public func render(into canvas: inout Canvas) {
    canvas.contrast = contrast
    CPURenderer().render(list, cache: cache, images: images, into: &canvas)
  }

  /// Renders only `region` (pixels: the frame's damage, M6m).
  public func render(into canvas: inout Canvas, region: Rect) {
    let r = (x0: Int(region.x), y0: Int(region.y), x1: Int(region.x + region.width) + 1, y1: Int(region.y + region.height) + 1)
    canvas.contrast = contrast
    CPURenderer().render(list, cache: cache, images: images, into: &canvas, region: r)
  }

  /// Renders only `region` (pixels) into a window's buffer, in place.
  public func render(into view: inout PixelView, region: (x0: Int, y0: Int, x1: Int, y1: Int)) {
    view.contrast = contrast
    CPURenderer().render(list, cache: cache, images: images, into: &view, region: region)
  }
}

public enum Chrome {
  /// Be's close box (`left`) or zoom box, a `size`-pixel square, in strokes
  /// a tenth of it wide (the storyboard's 10-unit drawings).
  static func beBox(_ p: inout Painter, _ x: Float, _ y: Float, _ size: Float, zoom: Bool, _ color: UInt32) {
    let u = size / 10
    func hLine(_ x0: Float, _ x1: Float, _ yy: Float) { p.fill(x + x0 * u, y + yy * u - u / 2, (x1 - x0) * u, u, color) }
    func vLine(_ xx: Float, _ y0: Float, _ y1: Float) { p.fill(x + xx * u - u / 2, y + y0 * u, u, (y1 - y0) * u, color) }
    if !zoom {
      // M.5 .5h9v9h-9z M2.5 7V2.5H7
      hLine(0, 10, 0.5)
      hLine(0, 10, 9.5)
      vLine(0.5, 0.5, 9.5)
      vLine(9.5, 0.5, 9.5)
      vLine(2.5, 2.5, 7)
      hLine(2.5, 7, 2.5)
    } else {
      // M.5 .5h5v5h-5z M5.5 3.5H9.5V9.5H3.5V5.5
      hLine(0, 6, 0.5)
      hLine(0, 6, 5.5)
      vLine(0.5, 0.5, 5.5)
      vLine(5.5, 0.5, 5.5)
      hLine(5.5, 10, 3.5)
      vLine(9.5, 3.5, 10)
      hLine(3.5, 10, 9.5)
      vLine(3.5, 5.5, 9.5)
    }
  }

  /// A window frame's geometry in the theme, in logical pixels, its tab
  /// at its top left: the tab's size, the body's border, and where the
  /// close and zoom boxes are in the tab.
  public struct WindowMetrics: Equatable, Sendable {
    public var tabWidth: Float
    public var tabHeight: Float
    public var border: Float
    public var box: Float
    /// How far from a corner the border can be grabbed to resize, and where
    /// the corner's marks are (`window.grip`'s size).
    public var grip: Float
    public var closeBox: (x: Float, y: Float)
    public var zoomBox: (x: Float, y: Float)
    public static func == (a: WindowMetrics, b: WindowMetrics) -> Bool {
      a.tabWidth == b.tabWidth && a.tabHeight == b.tabHeight && a.border == b.border && a.box == b.box
        && a.grip == b.grip && a.closeBox == b.closeBox && a.zoomBox == b.zoomBox
    }
  }

  /// The geometry `window` draws a frame titled `title` in; a window that
  /// can't be zoomed has no zoom box, and a tab no wider for it.
  public static func windowMetrics(_ p: Painter, title: String, focused: Bool, zoomable: Bool = true) -> WindowMetrics {
    let t = p.theme
    let tab = t.style(focused ? "window.tab.focused" : "window.tab")
    let widget = t.style(focused ? "window.tab.widget.focused" : "window.tab.widget")
    let body = t.style(focused ? "window.body.focused" : "window.body")
    let box = widget.textSize
    let gap = Theme.cqw(0.55), after = Theme.cqw(0.7)
    let titleWidth = p.measure(title, tab)
    let end = zoomable ? after + box : 0
    let tabWidth = tab.padding.left + box + gap + titleWidth + end + tab.padding.right
    let tabHeight = tab.padding.top + p.lineHeight(tab) + tab.padding.bottom + tab.border
    let boxY = tab.border + tab.padding.top + (p.lineHeight(tab) - box) / 2
    return WindowMetrics(tabWidth: tabWidth, tabHeight: tabHeight, border: body.border, box: box,
                         grip: t.style("window.grip").textSize,
                         closeBox: (tab.padding.left, boxY),
                         zoomBox: (tab.padding.left + box + gap + titleWidth + after, boxY))
  }

  /// The shadow a theme gives its windows (D200), from its `window.shadow`
  /// part: a colour (its alpha is the shadow's darkness), its offset (x to
  /// the right, y down) and its blur, all in logical pixels. nil where the
  /// theme has no such part, or it says `shadow=none`: a window has none.
  public static func windowShadow(_ t: Theme) -> (color: UInt32, x: Float, y: Float, blur: Float)? {
    guard t.defines("window.shadow") else { return nil }
    for case .shadow(let color, let x, let y, let blur) in t.style("window.shadow").materials where color >> 24 != 0 {
      return (color, x, y, max(0, blur))
    }
    return nil
  }

  /// How far a window's shadow reaches past its frame on any side, in
  /// logical pixels: the farther of its offsets, and its blur. 0 for none.
  public static func shadowReach(_ t: Theme) -> Float {
    guard let s = windowShadow(t) else { return 0 }
    return max(abs(s.x), abs(s.y)) + s.blur
  }

  /// `a` toward `b`, `part` of 256, channel by channel.
  static func mix(_ a: UInt32, _ b: UInt32, _ part: UInt32) -> UInt32 {
    var out: UInt32 = 0xFF00_0000
    for shift: UInt32 in [16, 8, 0] {
      let x = a >> shift & 0xFF, y = b >> shift & 0xFF
      out |= ((x * (256 - part) + y * part + 128) >> 8) << shift
    }
    return out
  }

  /// A frame's border, in the five shades of Haiku's default decorator
  /// (`DefaultDecorator.cpp`, `_DrawFrame` and `GetComponentColors`): ring
  /// i from the outside, one logical pixel each, lit from the top left; the
  /// outermost pixel at the bottom and right is the darkest. (x, y, width,
  /// height) is the whole border's outer edge.
  static func frame(_ p: inout Painter, _ x: Float, _ y: Float, _ width: Float, _ height: Float, _ body: Style) {
    let rings = Int(body.border.rounded(.up))
    guard rings > 0 else { return }
    let frame = body.fill | 0xFF00_0000, dark3 = body.stroke | 0xFF00_0000
    // The frame's colour darkened by a quarter, and by a half; and lightened.
    let d1 = mix(frame, dark3, 64), d2 = mix(frame, dark3, 128)
    let l2 = p.theme.color("bevel.light") | 0xFF00_0000
    let top = [d2, l2, frame, d1, d2], bottom = [dark3, d1, frame, l2, d2]
    // In device pixels, each ring from its own edge inward: snapped one by one as logical boxes, a ring at 150% was a pixel
    // wider on one side than on the other, as the far edge's halves rounded.
    let box = p.snapped(x, y, width, height)
    func fill(_ x: Float, _ y: Float, _ width: Float, _ height: Float, _ color: UInt32) {
      p.list.append(UIQuad(x: x, y: y, width: width, height: height, kind: UIQuad.shape, fill: color))
    }
    for i in 0..<rings {
      let o = ImageCache.floor(Float(i) * p.scale + 0.5), d = max(1, ImageCache.floor(Float(i + 1) * p.scale + 0.5) - o)
      let w = box.width - 2 * o, h = box.height - 2 * o
      guard w > 0, h > 0 else { break }
      let shade = min(4, i * 5 / rings)
      fill(box.x + o, box.y + o, w, d, top[shade])
      fill(box.x + o, box.y + o, d, h, top[shade])
      fill(box.x + o, box.y + box.height - o - d, w, d, bottom[shade])
      fill(box.x + box.width - o - d, box.y + o, d, h, bottom[shade])
    }
  }

  /// A close or zoom box: the theme's `window.tab.widget` part drawn as a
  /// button, a `size` square, with Be's mark in it.
  static func tabBox(_ p: inout Painter, _ x: Float, _ y: Float, _ size: Float, zoom: Bool, _ widget: Style) {
    p.shape(x, y, size, size, widget)
    let mark = (size * 0.625).rounded()
    beBox(&p, x + ((size - mark) / 2).rounded(), y + ((size - mark) / 2).rounded(), mark, zoom: zoom, widget.ink)
  }

  /// A window at (x, y) (tab and body), `width` by `height`, titled; its
  /// body's inside (the content's frame), in logical pixels. The tab sits
  /// on the border, which lies outside the content.
  @discardableResult
  public static func window(_ p: inout Painter, _ x: Float, _ y: Float, _ width: Float, _ height: Float,
                            title: String, focused: Bool, zoomable: Bool = true)
    -> (x: Float, y: Float, width: Float, height: Float)
  {
    let t = p.theme
    let tab = t.style(focused ? "window.tab.focused" : "window.tab")
    let widget = t.style(focused ? "window.tab.widget.focused" : "window.tab.widget")
    let body = t.style(focused ? "window.body.focused" : "window.body")
    let m = windowMetrics(p, title: title, focused: focused, zoomable: zoomable)
    let box = m.box
    let gap = Theme.cqw(0.55), after = Theme.cqw(0.7)
    let tabWidth = m.tabWidth, tabHeight = m.tabHeight
    // The shadow, under everything: the body's shape moved by the theme's
    // offset (down and right), fading past its edge. (Its inside is hidden
    // by the body drawn over it.)
    if let s = windowShadow(t) {
      var shade = Style(ink: 0)
      shade.materials = [.shadow(s.color, x: s.x, y: s.y, blur: s.blur)]
      p.shape(x, y + tabHeight, width, height - tabHeight, shade)
    }
    // The glow under the tab (the body's own is drawn with it), then the
    // body's ground and its border, then the tab over the border's top.
    if body.glow > 0 {
      var halo = Style(ink: 0)
      halo.cuts = tab.cuts
      halo.glow = body.glow
      halo.glowColor = body.glowColor
      p.shape(x, y, tabWidth, tabHeight + 1, halo)
    }
    var ground = body
    ground.border = 0
    ground.radius = 0
    ground.materials = body.materials.filter { if case .bevel = $0 { false } else { true } }
    p.shape(x, y + tabHeight, width, height - tabHeight, ground)
    frame(&p, x, y + tabHeight, width, height - tabHeight, body)
    if m.grip > 0 && m.border > 0 && m.grip < width - 2 * m.border && m.grip < height - tabHeight - 2 * m.border {
      // Two short lines across the border, a grip's length from its corner:
      // where the border can be grabbed, as Haiku marks it.
      let b = m.border, right = x + width, bottom = y + height
      let mark = mix(body.fill | 0xFF00_0000, body.stroke | 0xFF00_0000, 128)
      p.fill(right - b, bottom - m.grip, b, 1, mark)
      p.fill(right - m.grip, bottom - b, 1, b, mark)
    }
    p.shape(x, y, tabWidth, tabHeight + 1, tab)
    // The border's top edge runs under the tab: the tab has no bottom border.
    p.fill(x + tab.border, y + tabHeight, tabWidth - 2 * tab.border, 1, tab.fill)
    let lineY = y + tab.border + tab.padding.top
    let boxY = lineY + (p.lineHeight(tab) - box) / 2
    var cx = x + tab.padding.left
    tabBox(&p, cx, boxY, box, zoom: false, widget)
    cx += box + gap
    cx += p.text(title, cx, lineY, tab)
    cx += after
    if zoomable { tabBox(&p, cx, boxY, box, zoom: true, widget) }
    return (x + body.border, y + tabHeight + body.border, width - 2 * body.border, height - tabHeight - 2 * body.border)
  }

  /// An icon on the desktop (the storyboard's `.icon`): 3.8cqw, centred
  /// over its label in a column 7cqw wide whose top left is (x, y).
  public static func desktopIcon(_ p: inout Painter, _ x: Float, _ y: Float, _ icon: IconRef, label: String,
                                 selected: Bool = false)
  {
    let s = p.theme.style("desktop.icon")
    let size = Theme.cqw(3.8), column = Theme.cqw(7)
    p.icon(icon.name, x + (column - size) / 2, y, size: size, color: icon.color, emblem: icon.emblem,
           selected: selected)
    // A label that reads on any desk: a shadow under its text, and, when
    // its icon is selected, a chip of the selection's colours behind it
    // (the storyboard's `.desk .lbl`).
    let lw = p.measure(label, s)
    let lx = x + (column - lw) / 2, ly = y + size + Theme.cqw(0.3)
    if selected {
      let chip = p.theme.style("desktop.icon.selected")
      let pad = Theme.cqw(0.3)
      p.shape(lx - pad, ly - 1, lw + 2 * pad, p.lineHeight(s) + 2, chip)
      p.text(label, lx, ly, s, color: chip.ink)
    } else {
      // (Pale text, which is for a dark desk: dark text on a light
      // window has no need of one.)
      if Contrast.luminance(s.ink) > 0.5 { p.text(label, lx + 1, ly + 1, s, color: 0xB000_0000) }
      p.text(label, lx, ly, s)
    }
  }
}
