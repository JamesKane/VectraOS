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
}
