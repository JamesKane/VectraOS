// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's check of the pure integer colour attachments (gpucore(2); valhall 05 section 5.3.6, 08 section 8.4, 09 section 9.6.2):
// for each integer format the device draws into, a pass clears the target with an integer value (a clear of attachments), draws a
// rectangle of integers (meshint.frag: the vertex colour times 100), and a second pass that keeps the target (a load) draws another.
// Every texel is read back and judged exactly: the cleared value outside both rectangles, the first rectangle's value where
// the second doesn't cover it, the second's inside it, and a signed format's negative clear keeps its sign.

import GPUCore
import Sys

extension CoreCases {
  /// The value of component `k` of the texel at `offset` in `bytes`, `bits` wide, signed or not.
  func integerComponent(_ bytes: [UInt8], _ offset: Int, bits: Int, signed: Bool) -> Int64 {
    var v: UInt64 = 0
    for i in 0..<(bits / 8) { v |= UInt64(bytes[offset + i]) << UInt64(8 * i) }
    if signed && bits < 64 && v >> UInt64(bits - 1) & 1 == 1 { return Int64(bitPattern: v | ~((UInt64(1) << UInt64(bits)) - 1)) }
    return Int64(bitPattern: v)
  }

  func integerTargets() throws(GPUError) {
    let w = 16, h = 16
    let formats: [(PixelFormat, Int, Int, Bool)] = [
      (.r8uint, 1, 8, false), (.r8sint, 1, 8, true), (.rg8uint, 2, 8, false), (.rgba8sint, 4, 8, true), (.r16sint, 1, 16, true),
      (.rg16uint, 2, 16, false), (.rgba16sint, 4, 16, true), (.r32uint, 1, 32, false), (.rg32sint, 2, 32, true),
      (.rgba32uint, 4, 32, false),
    ]
    var made = 0
    for (format, comps, bits, signed) in formats {
      guard d.limits.formats(format).renderTarget else {
        skip("integer targets: \(name(format))", "not a render target")
        continue
      }
      let target = try image(format, Int32(w), Int32(h), usage: .renderTarget | .copySource | .copyDestination | .sampled)
      let pso = try meshPipeline(colors: [format], fragment: LoinnirShaders.meshintFrag)
      let first = try meshBuffer([Rect(x0: 4, y0: 4, x1: 12, y1: 12, color: [1, 0.5, 0.25, 1])], width: Float(w), height: Float(h))
      let second = try meshBuffer([Rect(x0: 0, y0: 0, x1: 6, y1: 6, color: [0.5, 1, 0.75, 0])], width: Float(w), height: Float(h))
      let clear: ClearColor = signed ? .sint(-7, 9, -11, 13) : .uint(7, 9, 11, 13)
      let cleared: [Int64] = signed ? [-7, 9, -11, 13] : [7, 9, 11, 13]
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(view: ImageView(target), load: .dontCare)])) { r in
        r.clearAttachments([.color(index: 0, clear)], rects: [ClearRect(x: 0, y: 0, width: UInt32(w), height: UInt32(h))])
        r.draw(pso, root: first.address, vertices: 6)
      }
      try run(list)
      var keep = GPUCommandList()
      if f.loadAttachments {
        keep.render(RenderingInfo(colors: [Attachment(view: ImageView(target), load: .load)])) { r in
          r.draw(pso, root: second.address, vertices: 6)
        }
      }
      let bpp = comps * bits / 8
      let readback = try d.allocate(.readback, bytes: w * h * bpp)
      keep.copy(target, to: readback)
      try run(keep)
      let px = read(readback, w * h * bpp)
      let one: [Int64] = [100, 50, 25, 100], two: [Int64] = [50, 100, 75, 0]
      var judged = 0
      for y in 0..<h {
        for x in 0..<w {
          var want = cleared
          if x >= 4 && x < 12 && y >= 4 && y < 12 { want = one }
          if f.loadAttachments && x < 6 && y < 6 { want = two }
          for k in 0..<comps {
            let got = integerComponent(px, (y * w + x) * bpp + k * bits / 8, bits: bits, signed: signed)
            judged += 1
            if got != want[k] { fail("integer targets \(name(format)): (\(x), \(y)) component \(k) reads \(got), expected \(want[k])") }
          }
        }
      }
      made += 1
      ok("integer targets: \(name(format)) cleared by a pass's clear, drawn into\(f.loadAttachments ? ", kept and drawn into again" : ""), \(judged) components exact")
    }
    if made == 0 { skip("integer targets", "no integer colour attachment formats") }
  }

  /// A 3D image of rg16sint with two mip levels, drawn into a slice at a time through 2D views of its slices (a 2D array view's
  /// layers are the slices of its level): each slice of each level gets a clear of its own and a rectangle, and the whole image is
  /// copied out and judged, every component exact.
  func integerVolume() throws(GPUError) {
    guard f.volumeImages, f.arrayImages, d.limits.formats(.rg16sint).renderTarget else {
      return skip("integer volume", "no 3D render targets of an integer format")
    }
    let w = 16, h = 16, slices = 4
    let target = try image(.rg16sint, Int32(w), Int32(h), depth: Int32(slices), mips: 2, dimension: .d3,
                           usage: .renderTarget | .copySource | .copyDestination)
    let pso = try meshPipeline(colors: [.rg16sint], fragment: LoinnirShaders.meshintFrag)
    let rect = try meshBuffer([Rect(x0: 4, y0: 4, x1: 12, y1: 12, color: [1, 0.5, 0.25, 1])], width: Float(w), height: Float(h))
    var list = GPUCommandList()
    // Level 0 is 16 x 16 x 4 and level 1 is 8 x 8 x 2. A slice's clear is its index, negative in level 1; the rectangle (x 4 to 12 of
    // level 0) is the same everywhere, drawn only into level 0.
    for z in 0..<slices {
      let view = ImageView(target, dimension: .d2, baseMip: 0, mipCount: 1, baseLayer: UInt32(z), layerCount: 1)
      list.render(RenderingInfo(colors: [Attachment(view: view, load: .dontCare)])) { r in
        r.clearAttachments([.color(index: 0, .sint(Int32(10 + z), Int32(-20 - z), 0, 0))],
                           rects: [ClearRect(x: 0, y: 0, width: UInt32(w), height: UInt32(h))])
        r.draw(pso, root: rect.address, vertices: 6)
      }
    }
    for z in 0..<(slices / 2) {
      let view = ImageView(target, dimension: .d2, baseMip: 1, mipCount: 1, baseLayer: UInt32(z), layerCount: 1)
      list.render(RenderingInfo(colors: [Attachment(view: view, load: .dontCare)])) { r in
        r.clearAttachments([.color(index: 0, .sint(Int32(-(30 + z)), Int32(40 + z), 0, 0))],
                           rects: [ClearRect(x: 0, y: 0, width: UInt32(w / 2), height: UInt32(h / 2))])
      }
    }
    let level0 = w * h * slices * 4, level1 = (w / 2) * (h / 2) * (slices / 2) * 4
    let readback = try d.allocate(.readback, bytes: level0 + level1)
    list.copy(target, to: readback, regions: [
      BufferImageRegion(subresource: ImageSubresourceLayers(mip: 0), imageExtent: Extent3D(width: UInt32(w), height: UInt32(h), depth: UInt32(slices))),
      BufferImageRegion(bufferOffset: level0, subresource: ImageSubresourceLayers(mip: 1),
                        imageExtent: Extent3D(width: UInt32(w / 2), height: UInt32(h / 2), depth: UInt32(slices / 2))),
    ])
    try run(list)
    let px = read(readback, level0 + level1)
    var judged = 0
    for z in 0..<slices {
      for y in 0..<h {
        for x in 0..<w {
          var want: [Int64] = [Int64(10 + z), Int64(-20 - z)]
          if x >= 4 && x < 12 && y >= 4 && y < 12 { want = [100, 50] }
          for k in 0..<2 {
            let got = integerComponent(px, (((z * h) + y) * w + x) * 4 + 2 * k, bits: 16, signed: true)
            judged += 1
            if got != want[k] { fail("integer volume: level 0 slice \(z) (\(x), \(y)) component \(k) reads \(got), expected \(want[k])") }
          }
        }
      }
    }
    for z in 0..<(slices / 2) {
      for y in 0..<(h / 2) {
        for x in 0..<(w / 2) {
          let want: [Int64] = [Int64(-(30 + z)), Int64(40 + z)]
          for k in 0..<2 {
            let got = integerComponent(px, level0 + (((z * (h / 2)) + y) * (w / 2) + x) * 4 + 2 * k, bits: 16, signed: true)
            judged += 1
            if got != want[k] { fail("integer volume: level 1 slice \(z) (\(x), \(y)) component \(k) reads \(got), expected \(want[k])") }
          }
        }
      }
    }
    ok("integer volume: rg16sint, a 3D image of two levels drawn into a slice at a time through 2D views, \(judged) components exact")
  }

  /// The 32-bit float colour attachments (raw tiles as the integer ones are, valhall 05 section 5.3.6): a pass clears the target to
  /// floats that need all 32 bits (a clear of attachments), draws a rectangle, and a second pass that keeps the target draws
  /// another; then a draw under a partial mask keeps the other channels. Every component is read back and judged (a draw within
  /// 1e-5 of the colour, a clear exactly).
  func floatTargets() throws(GPUError) {
    let w = 16, h = 16
    let formats: [(PixelFormat, Int)] = [(.r32float, 1), (.rg32float, 2), (.rgba32float, 4)]
    let clear: [Float] = [0.125, -2.5, 7.75, 100.0625]
    let colourOne: [Float] = [1, 0.5, 0.25, 1], colourTwo: [Float] = [0.5, 1, 0.75, 0]
    var made = 0
    for (format, comps) in formats {
      guard d.limits.formats(format).renderTarget else {
        skip("float targets: \(name(format))", "not a render target")
        continue
      }
      let bpp = comps * 4
      let target = try image(format, Int32(w), Int32(h), usage: .renderTarget | .copySource | .copyDestination | .sampled)
      let pso = try meshPipeline(colors: [format])
      let masked = try meshPipeline(colors: [format], attachmentBlends: [ColorBlendAttachment(writeMask: .red | .blue)])
      let first = try meshBuffer([Rect(x0: 4, y0: 4, x1: 12, y1: 12, color: colourOne)], width: Float(w), height: Float(h))
      let second = try meshBuffer([Rect(x0: 0, y0: 0, x1: 6, y1: 6, color: colourTwo)], width: Float(w), height: Float(h))
      let third = try meshBuffer([Rect(x0: 10, y0: 10, x1: 16, y1: 16, color: colourTwo)], width: Float(w), height: Float(h))
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(view: ImageView(target), load: .dontCare)])) { r in
        r.clearAttachments([.color(index: 0, .float(clear[0], clear[1], clear[2], clear[3]))],
                           rects: [ClearRect(x: 0, y: 0, width: UInt32(w), height: UInt32(h))])
        r.draw(pso, root: first.address, vertices: 6)
      }
      try run(list)
      var keep = GPUCommandList()
      if f.loadAttachments {
        keep.render(RenderingInfo(colors: [Attachment(view: ImageView(target), load: .load)])) { r in
          r.draw(pso, root: second.address, vertices: 6)
          r.draw(masked, root: third.address, vertices: 6)
        }
      }
      let readback = try d.allocate(.readback, bytes: w * h * bpp)
      keep.copy(target, to: readback)
      try run(keep)
      let px = read(readback, w * h * bpp)
      var judged = 0
      for y in 0..<h {
        for x in 0..<w {
          var want = clear
          var drawn = false
          if x >= 4 && x < 12 && y >= 4 && y < 12 {
            want = colourOne
            drawn = true
          }
          if f.loadAttachments && x < 6 && y < 6 {
            want = colourTwo
            drawn = true
          }
          // The masked draw writes red and blue only: of the channels the format has.
          var maskedWrite = false
          if f.loadAttachments && x >= 10 && y >= 10 {
            maskedWrite = true
            drawn = true
          }
          for k in 0..<comps {
            var expected = want[k]
            if maskedWrite {
              let other: [Float] = (x >= 10 && y >= 10 && x < 12 && y < 12) ? colourOne : clear
              expected = k == 0 || k == 2 ? colourTwo[k] : other[k]
            }
            var bits: UInt32 = 0
            for i in 0..<4 { bits |= UInt32(px[(y * w + x) * bpp + k * 4 + i]) << UInt32(8 * i) }
            let got = Float(bitPattern: bits)
            judged += 1
            let tolerance: Float = drawn ? 1e-5 * max(1, abs(expected)) : 0
            if !(abs(got - expected) <= tolerance) {
              fail("float targets \(name(format)): (\(x), \(y)) component \(k) reads \(got), expected \(expected)")
            }
          }
        }
      }
      made += 1
      ok("float targets: \(name(format)) cleared by a pass's clear to floats, drawn into\(f.loadAttachments ? ", kept, drawn into again and drawn under a partial mask" : ""), \(judged) components judged")
    }
    if made == 0 { skip("float targets", "no float colour attachment formats") }
  }

  /// The operation of a logic operation on the bits of a component `bits` wide, as the API says it (the source `s`, the destination `d`).
  func integerLogic(_ op: LogicOp, _ s: UInt64, _ d: UInt64) -> UInt64 {
    switch op {
    case .clear: return 0
    case .and: return s & d
    case .andReverse: return s & ~d
    case .copy: return s
    case .andInverted: return ~s & d
    case .noop: return d
    case .xor: return s ^ d
    case .or: return s | d
    case .nor: return ~(s | d)
    case .equivalent: return ~(s ^ d)
    case .invert: return ~d
    case .orReverse: return s | ~d
    case .copyInverted: return ~s
    case .orInverted: return ~s | d
    case .nand: return ~(s & d)
    case .set: return ~0
    }
  }

  /// A write mask and a logic operation on an integer target (blend shaders of the raw tile): a pass clears the target, one draw
  /// writes a rectangle under a partial mask (the channels the mask leaves keep the clear), another under a logic operation of the
  /// source and the clear (a masked one too). Every component of every texel is judged exactly.
  func integerWrites() throws(GPUError) {
    let w = 16, h = 16
    let formats: [(PixelFormat, Int, Int, Bool)] = [
      (.rgba8uint, 4, 8, false), (.rgba8sint, 4, 8, true), (.rg16sint, 2, 16, true), (.rg16uint, 2, 16, false),
      (.r32uint, 1, 32, false), (.rgba32sint, 4, 32, true), (.r8sint, 1, 8, true),
    ]
    // What a draw does: the channels it writes, and the logic operation if any.
    let draws: [(mask: UInt8, op: LogicOp?)] = [(0x5, nil), (0x2, nil), (0xF, .xor), (0xF, .orReverse), (0xF, .nand), (0x6, .and), (0xF, .invert)]
    var made = 0
    for (format, comps, bits, signed) in formats {
      guard d.limits.formats(format).renderTarget else {
        skip("integer writes: \(name(format))", "not a render target")
        continue
      }
      var judged = 0
      for draw in draws {
        // Only the channels the format has count: a mask of none of them writes nothing, one of all of them is a plain write.
        let mask = draw.mask & UInt8((1 << comps) - 1)
        let target = try image(format, Int32(w), Int32(h), usage: .renderTarget | .copySource | .copyDestination | .sampled)
        let pso = try meshPipeline(
          colors: [format], attachmentBlends: [ColorBlendAttachment(writeMask: ColorMask(rawValue: draw.mask))], logicOp: draw.op,
          fragment: LoinnirShaders.meshintFrag)
        let rect = try meshBuffer([Rect(x0: 4, y0: 4, x1: 12, y1: 12, color: [1, 0.5, 0.25, 1])], width: Float(w), height: Float(h))
        let clear: ClearColor = signed ? .sint(-7, 9, -11, 13) : .uint(7, 9, 11, 13)
        let cleared: [Int64] = signed ? [-7, 9, -11, 13] : [7, 9, 11, 13]
        let source: [Int64] = [100, 50, 25, 100]
        var list = GPUCommandList()
        list.render(RenderingInfo(colors: [Attachment(view: ImageView(target), load: .dontCare)])) { r in
          r.clearAttachments([.color(index: 0, clear)], rects: [ClearRect(x: 0, y: 0, width: UInt32(w), height: UInt32(h))])
          r.draw(pso, root: rect.address, vertices: 6)
        }
        let bpp = comps * bits / 8
        let readback = try d.allocate(.readback, bytes: w * h * bpp)
        list.copy(target, to: readback)
        try run(list)
        let px = read(readback, w * h * bpp)
        let field: UInt64 = bits == 64 ? ~0 : (UInt64(1) << UInt64(bits)) - 1
        for y in 0..<h {
          for x in 0..<w {
            let inside = x >= 4 && x < 12 && y >= 4 && y < 12
            for k in 0..<comps {
              var want = cleared[k]
              if inside && mask & (1 << UInt8(k)) != 0 {
                if let op = draw.op {
                  let r = integerLogic(op, UInt64(bitPattern: source[k]) & field, UInt64(bitPattern: cleared[k]) & field) & field
                  want = signed && r >> UInt64(bits - 1) & 1 == 1 ? Int64(bitPattern: r | ~field) : Int64(bitPattern: r)
                } else {
                  want = source[k]
                }
              }
              let got = integerComponent(px, (y * w + x) * bpp + k * bits / 8, bits: bits, signed: signed)
              judged += 1
              if got != want {
                // The whole texel, so a failure says what each component read (the console drops lines).
                var line = "integer writes \(name(format)) \(bits)-bit x\(comps) mask \(draw.mask) \(draw.op.map { "\($0)" } ?? "none"): (\(x), \(y)) component \(k) reads \(got), expected \(want); texel"
                for c in 0..<comps { line += " \(integerComponent(px, (y * w + x) * bpp + c * bits / 8, bits: bits, signed: signed))" }
                fail(line)
              }
            }
          }
        }
      }
      made += 1
      ok("integer writes: \(name(format)) under \(draws.count) masks and logic operations, \(judged) components exact")
    }
    if made == 0 { skip("integer writes", "no integer colour attachment formats") }
  }

  /// A `clearAttachments` that clears one target of several leaves the others as they were (the clear's draws leave the targets they
  /// don't clear off): a pass of an unsigned integer, a float and a signed integer target clears all three, then clears each one
  /// again alone, and every texel of the other two is judged exactly.
  func clearsOfOneOfSeveral() throws(GPUError) {
    guard f.clearAttachments else {
      skip("clear of one attachment of several", "no clear attachments")
      return
    }
    let formats: [PixelFormat] = [.r32uint, .rgba8, .rg16sint]
    for format in formats where !d.limits.formats(format).renderTarget {
      skip("clear of one attachment of several", "\(name(format)) is not a render target")
      return
    }
    let w = 8, h = 8
    // The first clear of each target, then the second, and the bytes of a texel of each.
    let first: [ClearColor] = [.uint(7, 0, 0, 0), .float(0, 1, 0, 1), .sint(-3, 5, 0, 0)]
    let second: [ClearColor] = [.uint(300, 0, 0, 0), .float(1, 0, 1, 0), .sint(1000, -2000, 0, 0)]
    let firstBytes: [[UInt8]] = [[7, 0, 0, 0], [0, 255, 0, 255], [0xFD, 0xFF, 5, 0]]
    let secondBytes: [[UInt8]] = [[0x2C, 1, 0, 0], [255, 0, 255, 0], [0xE8, 3, 0x30, 0xF8]]
    var judged = 0
    for only in 0..<3 {
      var targets: [GPUImage] = []
      for format in formats {
        targets.append(try image(format, Int32(w), Int32(h), usage: .renderTarget | .copySource | .copyDestination))
      }
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: targets.map { Attachment(image: $0, load: .dontCare) })) { r in
        let all = ClearRect(x: 0, y: 0, width: UInt32(w), height: UInt32(h))
        r.clearAttachments([.color(index: 0, first[0]), .color(index: 1, first[1]), .color(index: 2, first[2])], rects: [all])
        r.clearAttachments([.color(index: only, second[only])], rects: [all])
      }
      var reads: [GPUMemory] = []
      for i in 0..<3 {
        let m = try d.allocate(.readback, bytes: w * h * 4)
        list.copy(targets[i], to: m)
        reads.append(m)
      }
      try run(list)
      for i in 0..<3 {
        let px = read(reads[i], w * h * 4)
        let want = i == only ? secondBytes[i] : firstBytes[i]
        for t in 0..<(w * h) {
          for k in 0..<4 {
            judged += 1
            if px[t * 4 + k] != want[k] {
              fail("clear of attachment \(only) of three: target \(i) (\(name(formats[i]))) texel \(t) byte \(k) reads \(px[t * 4 + k]), expected \(want[k])")
            }
          }
        }
      }
    }
    ok("clear of one attachment of several: an unsigned integer, a float and a signed integer target, each cleared alone, the others kept, \(judged) bytes exact")
  }
}
