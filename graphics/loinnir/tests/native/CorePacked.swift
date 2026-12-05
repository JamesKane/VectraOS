// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's check of the 16-bit packed colour formats (gpucore(2); valhall 05 sections 5.2.2.1 and 5.3.6, 08 section 8.4,
// 09 section 9.6.2). For each of the ten formats, judged from the layout Vulkan's name gives (the first channel named is the
// most significant field), field by field:
//
// - a clear then a copy out: each field the clear value's in the field's steps;
// - for those the device draws into: a pass that clears, a rectangle drawn over it, and a second pass that keeps the target and blends
//   a half-transparent rectangle over both, read back as the format stores it: the cleared and the drawn regions the colours in
//   the field's steps, the blended one within one step of the field (the blender rounds its own way);
// - sampled: a texel of each field's own values read by a shader as floats and written as rgba8, within one step of 8 bits;
// - a blit from an rgba8 image into the format, each field the texel's in the field's steps.
//
// "In the field's steps" is Vulkan's conversion to unorm: a value that is a whole step must be stored as it; one between two
// steps may be stored as either (the nearest is only a "should", and ties have no rule). The Mali backend is held to the
// nearest, its driver's own rounding, either at a tie.
//
// A format the device lists with no capabilities (those whose alpha is the least significant bit, which the texture unit and the tile
// buffer have no word for) is judged by the clear and the copy alone.

import GPUCore
import Sys

extension CoreCases {
  /// The fields of a packed format: for red, green, blue and alpha its least significant bit and width in the 16-bit word (width 0:
  /// not stored).
  struct PackedLayout {
    var shift: [Int]
    var width: [Int]

    /// The field values of a word, -1 for a channel the format lacks.
    func fields(_ word: UInt16) -> [Int] {
      var out: [Int] = []
      for c in 0..<4 { out.append(width[c] == 0 ? -1 : (Int(word) >> shift[c]) & ((1 << width[c]) - 1)) }
      return out
    }

    func word(_ fields: [Int]) -> UInt16 {
      var w = 0
      for c in 0..<4 where width[c] != 0 { w |= fields[c] << shift[c] }
      return UInt16(w)
    }

    /// The field a value in [0, 1] rounds to.
    func field(_ c: Int, _ v: Float) -> Int { Int(min(max(v, 0), 1) * Float((1 << width[c]) - 1) + 0.5) }

    /// The fields a value in [0, 1] may be stored as: the step it is, or the steps either side; with `nearest`, only the nearer
    /// of those (both at a tie). -1 for a channel the format lacks.
    func steps(_ c: Int, _ v: Float, nearest: Bool) -> ClosedRange<Int> {
      guard width[c] != 0 else { return -1 ... -1 }
      let scaled = min(max(v, 0), 1) * Float((1 << width[c]) - 1)
      let below = Int(scaled)
      let past = scaled - Float(below)
      if past == 0 || (nearest && past < 0.5) { return below ... below }
      if nearest && past > 0.5 { return below + 1 ... below + 1 }
      return below ... below + 1
    }
  }

  func packedLayout(_ f: PixelFormat) -> PackedLayout? {
    switch f {
    case .r5g6b5: return PackedLayout(shift: [11, 5, 0, 0], width: [5, 6, 5, 0])
    case .b5g6r5: return PackedLayout(shift: [0, 5, 11, 0], width: [5, 6, 5, 0])
    case .r4g4b4a4: return PackedLayout(shift: [12, 8, 4, 0], width: [4, 4, 4, 4])
    case .b4g4r4a4: return PackedLayout(shift: [4, 8, 12, 0], width: [4, 4, 4, 4])
    case .a4r4g4b4: return PackedLayout(shift: [8, 4, 0, 12], width: [4, 4, 4, 4])
    case .a4b4g4r4: return PackedLayout(shift: [0, 4, 8, 12], width: [4, 4, 4, 4])
    case .r5g5b5a1: return PackedLayout(shift: [11, 6, 1, 0], width: [5, 5, 5, 1])
    case .b5g5r5a1: return PackedLayout(shift: [1, 6, 11, 0], width: [5, 5, 5, 1])
    case .a1r5g5b5: return PackedLayout(shift: [10, 5, 0, 15], width: [5, 5, 5, 1])
    case .a1b5g5r5: return PackedLayout(shift: [0, 5, 10, 15], width: [5, 5, 5, 1])
    default: return nil
    }
  }

  func packedName(_ f: PixelFormat) -> String {
    switch f {
    case .r5g6b5: return "r5g6b5"
    case .b5g6r5: return "b5g6r5"
    case .r4g4b4a4: return "r4g4b4a4"
    case .b4g4r4a4: return "b4g4r4a4"
    case .a4r4g4b4: return "a4r4g4b4"
    case .a4b4g4r4: return "a4b4g4r4"
    case .r5g5b5a1: return "r5g5b5a1"
    case .b5g5r5a1: return "b5g5r5a1"
    case .a1r5g5b5: return "a1r5g5b5"
    case .a1b5g5r5: return "a1b5g5r5"
    default: return "another format"
    }
  }

  func packedWords(_ bytes: [UInt8]) -> [UInt16] {
    var out: [UInt16] = []
    var i = 0
    while i + 1 < bytes.count {
      out.append(UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8)
      i += 2
    }
    return out
  }

  /// Compares the fields of `word` with `want` (-1 where the format lacks the channel), each within `tolerance` steps of its range.
  func packedMismatch(_ layout: PackedLayout, _ word: UInt16, _ want: [ClosedRange<Int>], tolerance: Int) -> String? {
    let got = layout.fields(word)
    for c in 0..<4 where layout.width[c] != 0 && (got[c] < want[c].lowerBound - tolerance || got[c] > want[c].upperBound + tolerance) {
      let low = want[c].lowerBound, high = want[c].upperBound
      let expected = low == high ? "\(low)" : "\(low) or \(high)"
      return "channel \(c) reads \(got[c]), expected \(expected) within \(tolerance) (word \(String(word, radix: 16)))"
    }
    return nil
  }

  /// Whether a packed field must be the nearest step: on our own driver.
  var packedNearest: Bool { d.backend.utf8.elementsEqual("mali".utf8) }

  func packedFormats() throws(GPUError) {
    guard f.imageRegionCopies, f.copyImage, f.clearImage else { return skip("packed formats", "no region copies or clears") }
    let all: [PixelFormat] = [.r5g6b5, .b5g6r5, .r4g4b4a4, .b4g4r4a4, .a4r4g4b4, .a4b4g4r4, .r5g5b5a1, .b5g5r5a1, .a1r5g5b5, .a1b5g5r5]
    let usage: ImageUsage = .copySource | .copyDestination
    var judged = 0
    var listed = 0
    for format in all {
      guard let layout = packedLayout(format) else { continue }
      var isListed = false
      for e in d.limits.formatTable where e.format == format { isListed = true }
      guard isListed else {
        skip("packed formats: \(packedName(format))", "the device doesn't list it")
        continue
      }
      listed += 1
      let caps = d.limits.formats(format)
      // Clears: each field of a texel the value rounded to the field's width, every texel the same.
      let colours: [[Float]] = [[1, 0, 0, 1], [0, 1, 0, 0], [0, 0, 1, 0], [0.2, 0.4, 0.6, 0.8], [0.5, 0.25, 0.75, 0.3]]
      for colour in colours {
        let image = try self.image(format, 4, 4, usage: usage)
        let out = try d.allocate(.readback, bytes: 32)
        var list = GPUCommandList()
        list.clear(image, color: .float(colour[0], colour[1], colour[2], colour[3]))
        list.copy(image, to: out, regions: [BufferImageRegion(imageExtent: Extent3D(width: 4, height: 4))])
        try run(list)
        let words = packedWords(read(out, 32))
        var want: [ClosedRange<Int>] = []
        for c in 0..<4 { want.append(layout.steps(c, colour[c], nearest: packedNearest)) }
        for (t, w) in words.enumerated() {
          judged += 1
          if let m = packedMismatch(layout, w, want, tolerance: 0) { bad("packed \(packedName(format)): clear, texel \(t): \(m)") }
        }
      }
      guard caps.renderTarget, f.loadAttachments else { continue }
      try packedPasses(format, layout, judged: &judged)
      if caps.sampled { try packedSampled(format, layout, judged: &judged) }
      if caps.blitDestination { try packedBlit(format, layout, judged: &judged) }
    }
    if listed == 0 { skip("packed formats", "the device lists none") } else {
      ok("packed formats: \(listed) 16-bit formats cleared and copied out, drawn into, blended over, sampled and blitted into as the device allows, \(judged) fields judged by Vulkan's layout")
    }
  }

  /// A target of the format cleared by a pass, drawn into with a rectangle, then kept by a second pass that blends a half-transparent
  /// rectangle over both: read back and judged field by field.
  func packedPasses(_ format: PixelFormat, _ layout: PackedLayout, judged: inout Int) throws(GPUError) {
    let w = 16, h = 16
    let target = try image(format, Int32(w), Int32(h), usage: .renderTarget | .copySource | .copyDestination | .sampled)
    let opaque = try meshPipeline(colors: [format])
    let over = try meshPipeline(colors: [format], attachmentBlends: [.alphaOver])
    let first = try meshBuffer([Rect(x0: 4, y0: 4, x1: 12, y1: 12, color: [1, 0, 0, 1])], width: Float(w), height: Float(h))
    let second = try meshBuffer([Rect(x0: 0, y0: 0, x1: 6, y1: 6, color: [0, 0, 1, 0.5])], width: Float(w), height: Float(h))
    let clear: [Float] = [0.2, 0.4, 0.6, 0.8]
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(view: ImageView(target), load: .clear(clear[0], clear[1], clear[2], clear[3]))])) { r in
      r.draw(opaque, root: first.address, vertices: 6)
    }
    list.render(RenderingInfo(colors: [Attachment(view: ImageView(target), load: .load)])) { r in
      r.draw(over, root: second.address, vertices: 6)
    }
    let out = try d.allocate(.readback, bytes: w * h * 2)
    list.copy(target, to: out)
    try run(list)
    let words = packedWords(read(out, w * h * 2))
    // What each region holds as the format stores it (alpha reads 1 where the format has none).
    var cleared: [Int] = [], drawn: [Int] = []
    var clearedMay: [ClosedRange<Int>] = [], drawnMay: [ClosedRange<Int>] = []
    for c in 0..<4 {
      cleared.append(layout.width[c] == 0 ? -1 : layout.field(c, clear[c]))
      drawn.append(layout.width[c] == 0 ? -1 : layout.field(c, [1, 0, 0, 1][c]))
      clearedMay.append(layout.steps(c, clear[c], nearest: packedNearest))
      drawnMay.append(layout.steps(c, [1, 0, 0, 1][c], nearest: packedNearest))
    }
    func back(_ fields: [Int], _ c: Int) -> Float { layout.width[c] == 0 ? 1 : Float(fields[c]) / Float((1 << layout.width[c]) - 1) }
    func blended(_ under: [Int]) -> [Int] {
      var out: [Int] = []
      let src: [Float] = [0, 0, 1, 0.5]
      for c in 0..<4 {
        guard layout.width[c] != 0 else {
          out.append(-1)
          continue
        }
        let dst = back(under, c)
        let v = c < 3 ? src[c] * 0.5 + dst * 0.5 : 0.5 + dst * 0.5
        out.append(layout.field(c, v))
      }
      return out
    }
    for y in 0..<h {
      for x in 0..<w {
        let inFirst = x >= 4 && x < 12 && y >= 4 && y < 12
        let inSecond = x < 6 && y < 6
        let under = inFirst ? drawn : cleared
        var want = inFirst ? drawnMay : clearedMay
        if inSecond {
          let mixed = blended(under)
          for c in 0..<4 { want[c] = mixed[c] ... mixed[c] }
        }
        judged += 1
        // The blended region is within one step of its field; the cleared and the drawn are the colours in the field's steps.
        if let m = packedMismatch(layout, words[y * w + x], want, tolerance: inSecond ? 1 : 0) {
          bad("packed \(packedName(format)): pass, (\(x), \(y)): \(m)")
        }
      }
    }
  }

  /// A texel of the format with each field at a value of its own, copied in and sampled by a shader into an rgba8 tile: each channel
  /// the field over its largest value, to 8 bits within 1 (a channel the format lacks is not judged for colour, alpha reads 1).
  func packedSampled(_ format: PixelFormat, _ layout: PackedLayout, judged: inout Int) throws(GPUError) {
    var fields: [Int] = []
    for c in 0..<4 {
      let top = layout.width[c] == 0 ? 0 : (1 << layout.width[c]) - 1
      fields.append(c == 3 ? top : (top * (c + 1) + 3) / 4)  // a quarter, a half and three quarters of the way, alpha full
    }
    if layout.width[3] != 0 && layout.width[3] > 1 { fields[3] = (((1 << layout.width[3]) - 1) * 3 + 2) / 4 }
    let word = layout.word(fields)
    let texel = [UInt8(word & 255), UInt8(word >> 8)]
    var want: [UInt8] = []
    for c in 0..<4 {
      if layout.width[c] == 0 {
        want.append(255)
      } else {
        want.append(UInt8(Float(fields[c]) / Float((1 << layout.width[c]) - 1) * 255 + 0.5))
      }
    }
    let texture = try image(format, 4, 4, usage: .sampled | .copyDestination)
    var data: [UInt8] = []
    for _ in 0..<16 { data.append(contentsOf: texel) }
    let upload = try d.allocate(.upload, bytes: data.count)
    store(upload, bytes: data)
    var list = GPUCommandList()
    list.copy(upload, to: texture)
    let table = try d.allocate(.upload, bytes: 32)
    let slot = textureBase + 100
    try d.writeTexture(slot, ImageView(texture))
    params(table, 0, texture: slot, sampler: 1)
    try d.writeSampler(1, SamplerDescriptor(filter: .nearest, addressMode: .clampToEdge, mipmapMode: .nearest))
    let pso = try quadPipeline(LoinnirShaders.sampleFrag)
    let px = try drawTilesApart(pso, table, count: 1, before: list)
    for y in 0..<8 {
      for x in 0..<8 {
        let p = pixel(px, 8, x, y)
        judged += 1
        if !near(p, want, 1) { bad("packed \(packedName(format)): sampled, (\(x), \(y)) reads \(hex(p)), expected \(hex(want)) within 1") }
      }
    }
  }

  /// An rgba8 image of four colours blitted into the format (the texture unit reads it, the blit kernel stores each field), each field
  /// the colour rounded to the field's width.
  func packedBlit(_ format: PixelFormat, _ layout: PackedLayout, judged: inout Int) throws(GPUError) {
    guard f.blitImage, d.limits.formats(.rgba8).blitSource else { return }
    let colours: [[UInt8]] = [[255, 0, 0, 255], [0, 255, 0, 0], [0, 0, 255, 0], [51, 102, 153, 204]]
    var data: [UInt8] = []
    for c in colours { data.append(contentsOf: c) }
    let source = try image(.rgba8, 4, 1, usage: .copySource | .copyDestination | .sampled)
    let dest = try image(format, 4, 1, usage: .copySource | .copyDestination)
    let upload = try d.allocate(.upload, bytes: data.count)
    store(upload, bytes: data)
    let out = try d.allocate(.readback, bytes: 8)
    var list = GPUCommandList()
    list.copy(upload, to: source)
    list.blitImage(source, to: dest, regions: [ImageBlitRegion(srcMax: Offset3D(x: 4, y: 1, z: 1), dstMax: Offset3D(x: 4, y: 1, z: 1))],
                   filter: .nearest)
    list.copy(dest, to: out, regions: [BufferImageRegion(imageExtent: Extent3D(width: 4, height: 1))])
    try run(list)
    let words = packedWords(read(out, 8))
    for (i, c) in colours.enumerated() {
      var want: [ClosedRange<Int>] = []
      for k in 0..<4 { want.append(layout.steps(k, Float(c[k]) / 255, nearest: packedNearest)) }
      judged += 1
      if let m = packedMismatch(layout, words[i], want, tolerance: 0) { bad("packed \(packedName(format)): blit, texel \(i): \(m)") }
    }
  }
}
