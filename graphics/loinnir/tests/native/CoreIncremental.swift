// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's cases of passes the tiler's heap cannot hold, and of multisampled samples written under a mask and read back.
//
// `incrementalRender` (the Mali backend's): a device whose tiler heap may grow to one chunk, and passes whose polygon lists
// are many times that. The firmware has no chunk to grant, runs the handler the pass registered (graphics/mali's
// IncrementalRender), which renders what is tiled into the attachments and gives the heap its chunks back; the pass goes on
// and ends from what was stored. Every pixel is judged: a part lost, rendered twice, or loaded wrong shows in the sums, and
// the count of handler runs (the device's `incrementalRuns`) says the passes really were rendered in parts.
//
// `maskedSamples`: each sample of a four-sample colour image, of a depth image, and of a depth image drawn with no colour
// attachment and an empty fragment shader (the CTS's `empty_fs.masked_samples`) written by a draw of its own under a one-sample
// mask, and read by a compute shader that fetches each sample of the image as a multisampled texture.

import GPUCore
import GPUCoreMali
import Sys

extension CoreCases {
  // MARK: Passes of more than the heap holds

  /// 256 rectangles drawn additively over a 4096 by 2048 target, each starting at the left edge and 16 pixels wider than the
  /// one before: a pixel of column x is covered by 256 - x / 16 of them, so its red is that count (255 at most). The same, with
  /// a depth attachment, the second half of the draws behind the first's depth: where the depth is lost they would add.
  func incrementalRender(_ mali: MaliDevice) {
    let w = 4096, h = 2048, n = 256
    let name = "incremental render"
    do throws(GPUError) {
      guard let format = depthFormat() else { return skip(name, "no depth format") }
      var rects: [Rect] = []
      for i in 0..<n {
        rects.append(Rect(x0: 0, y0: 0, x1: Float(16 * (i + 1)), y1: Float(h), zLeft: 0.5, zRight: 0.5, color: [1.0 / 255, 0, 0, 0]))
      }
      let mesh = try meshBuffer(rects, width: Float(w), height: Float(h))
      let add = ColorBlendAttachment(enabled: true, srcColor: .one, dstColor: .one, colorOp: .add, srcAlpha: .one, dstAlpha: .one, alphaOp: .add)
      let plain = try meshPipeline(attachmentBlends: [add])
      // A pass that outgrows the heap (a probe: whatever its draws, the device lays the pass out for it).
      let target = try colorTarget(Int32(w), Int32(h))
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
        for i in 0..<n { r.draw(plain, root: mesh.address + UInt64(192 * i), vertices: 6) }
      }
      let before = mali.incrementalRuns
      var px = try readBack(list, target)
      let runs = mali.incrementalRuns - before
      var columns = [Int](repeating: 0, count: w)
      for x in 0..<w { columns[x] = min(255, n - x / 16) }
      var result = judgeColumns(px, w, h, name, columns)
      print("loinnir-test: \(name): \(n) additive draws over \(w) x \(h): the handler ran \(runs) times, \(result.wrong) of \(result.judged) judged pixels wrong")
      if runs == 0 { bad("\(name): the handler never ran: the pass fitted the heap") }
      if result.wrong == 0 && runs > 0 {
        ok("\(name): a pass of \(n) draws over a heap of one chunk, rendered in \(runs) parts, \(result.judged) pixels exact within 1")
      }
      // With a depth attachment kept: draws 0 to 127 pass the depth test in order (each nearer), draws 128 to 255 are behind
      // all of them where the first half covers.
      var deep: [Rect] = []
      for i in 0..<n {
        let z: Float = i < n / 2 ? 0.5 - Float(i) * 0.002 : 0.9
        let x1 = Float(16 * (i < n / 2 ? i + 1 : i + 1 - n / 2))
        deep.append(Rect(x0: 0, y0: 0, x1: x1, y1: Float(h), zLeft: z, zRight: z, color: [1.0 / 255, 0, 0, 0]))
      }
      let deepMesh = try meshBuffer(deep, width: Float(w), height: Float(h))
      let withDepth = try meshPipeline(depthFormat: format, depthStencil: DepthStencilState(depthTest: true, depthWrite: true, depthCompare: .less),
                                       attachmentBlends: [add])
      let zTarget = try colorTarget(Int32(w), Int32(h))
      let depthImage = try image(format, Int32(w), Int32(h), usage: .depthStencilTarget)
      list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: zTarget, load: .clear(0, 0, 0, 1))],
                                depthStencil: DepthStencilAttachment(image: depthImage, depthStore: .store, clearDepth: 1))) { r in
        for i in 0..<n { r.draw(withDepth, root: deepMesh.address + UInt64(192 * i), vertices: 6) }
      }
      let beforeDepth = mali.incrementalRuns
      px = try readBack(list, zTarget)
      let depthRuns = mali.incrementalRuns - beforeDepth
      // The first half's rectangle i covers x < 16 (i + 1): column x is covered by 128 - x / 16 of them (none from x = 2048), and
      // the second half's draws, behind, add nowhere that the first half drew.
      for x in 0..<w { columns[x] = x < 2048 ? min(255, n / 2 - x / 16) : 0 }
      result = judgeColumns(px, w, h, "\(name) with depth", columns)
      print("loinnir-test: \(name) with depth: the handler ran \(depthRuns) times, \(result.wrong) of \(result.judged) judged pixels wrong")
      if depthRuns == 0 { bad("\(name) with depth: the handler never ran") }
      if result.wrong == 0 && depthRuns > 0 {
        ok("\(name): the same with a depth attachment kept across the parts (the depth tested after each), rendered in \(depthRuns) parts, \(result.judged) pixels exact within 1")
      }
    } catch { caught(name, error) }
  }

  /// Judges the red of column x of `px` (a `w` by `h` image of four bytes a pixel) against `red[x]` within 1, and the other
  /// channels against 0, 0 and 255: every pixel of the first three rows and of every 61st after, and says the first that differ.
  func judgeColumns(_ px: [UInt8], _ w: Int, _ h: Int, _ label: String, _ red: [Int]) -> (judged: Int, wrong: Int) {
    var judged = 0
    var wrong = 0
    var y = 0
    while y < h {
      for x in 0..<w {
        let o = (y * w + x) * 4
        judged += 1
        if abs(Int(px[o]) - red[x]) > 1 || px[o + 1] != 0 || px[o + 2] != 0 || px[o + 3] != 255 {
          wrong += 1
          if wrong <= 6 { bad("\(label): (\(x), \(y)) reads \(hex([px[o], px[o + 1], px[o + 2], px[o + 3]])), expected red \(red[x])") }
        }
      }
      y += y < 3 ? 1 : 61
    }
    return (judged, wrong)
  }

  // MARK: Samples written under a mask

  /// The value sample `k` is given in the masked-samples cases.
  func sampleValue(_ k: Int) -> Float { Float(k + 1) / 4 }

  /// Reads every sample of the 8 by 8 multisampled texture in heap slot `slot` with the compute shader, the samples of a pixel
  /// together.
  func fetchSamples(_ shader: GPUPipeline, slot: UInt32, samples: Int, before list: GPUCommandList) throws(GPUError) -> [Float] {
    let out = try d.allocate(.readback, bytes: 8 * 8 * samples * 4)
    let params = try d.allocate(.upload, bytes: 64)
    let p = unsafe params.pointer!
    unsafe p.storeBytes(of: slot, toByteOffset: 0, as: UInt32.self)
    unsafe p.storeBytes(of: UInt32(samples), toByteOffset: 4, as: UInt32.self)
    unsafe p.storeBytes(of: out.address, toByteOffset: 8, as: UInt64.self)
    var l = list
    l.barrier()
    l.dispatch(shader, root: params.address, x: 1, y: 1)
    l.barrier()
    try run(l)
    var values = [Float](repeating: 0, count: 8 * 8 * samples)
    let o = unsafe out.pointer!.assumingMemoryBound(to: Float.self)
    for i in 0..<values.count { values[i] = unsafe o[i] }
    return values
  }

  func judgeSamples(_ label: String, _ got: [Float], _ want: [Float], tolerance: Float) {
    var wrong = 0
    var means = [Float](repeating: 0, count: 4)
    for i in 0..<got.count {
      means[i % 4] += got[i] / 64
      if abs(got[i] - want[i % 4]) > tolerance {
        wrong += 1
        if wrong <= 4 { bad("masked samples: \(label): pixel \(i / 4) sample \(i % 4) reads \(got[i]), expected \(want[i % 4])") }
      }
    }
    print("loinnir-test: masked samples: \(label): per-sample means \(means[0]) \(means[1]) \(means[2]) \(means[3]) (want \(want[0]) \(want[1]) \(want[2]) \(want[3])), \(wrong) of \(got.count) wrong")
    if wrong == 0 { ok("masked samples: \(label): every sample of the 4-sample image reads what its own draw wrote, \(got.count) fetches exact") }
  }

  func maskedSamples() throws(GPUError) {
    guard f.multisample, f.sampledImages, d.limits.maxSamples >= 4 else { return skip("masked samples", "no multisampled images") }
    guard let format = depthFormat(), d.limits.formats(format).depthSamples.contains(4), d.limits.formats(format).sampled
    else { return skip("masked samples", "no sampled four-sample depth") }
    let shader = try d.makeComputePipeline(spirv: LoinnirShaders.msreadComp)
    let w = 8, h = 8
    var rects: [Rect] = []
    for k in 0..<4 {
      let v = sampleValue(k)
      rects.append(Rect(x0: 0, y0: 0, x1: Float(w), y1: Float(h), zLeft: v, zRight: v, color: [v, 0, 0, 1]))
    }
    let mesh = try meshBuffer(rects, width: Float(w), height: Float(h))
    func mask(_ bits: UInt64) -> MultisampleState { MultisampleState(samples: 4, sampleMask: bits) }
    let wantSamples: [Float] = [0.25, 0.5, 0.75, 1]
    var colourPSOs: [GPUPipeline] = []
    var depthPSOs: [GPUPipeline] = []
    for k in 0..<4 {
      colourPSOs.append(try meshPipeline(multisample: mask(UInt64(1) << UInt64(k))))
      depthPSOs.append(try meshPipeline(depthFormat: format, depthStencil: DepthStencilState(depthTest: true, depthWrite: true, depthCompare: .always),
                                        multisample: mask(UInt64(1) << UInt64(k))))
    }
    // Colour: draw k writes red v_k to sample k only.
    do {
      let ms = try image(.rgba8, Int32(w), Int32(h), samples: 4, usage: .renderTarget | .sampled)
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: ms, load: .clear(0, 0, 0, 1), store: .store)])) { r in
        for k in 0..<4 {
          r.draw(colourPSOs[k], root: mesh.address + UInt64(192 * k), vertices: 6)
        }
      }
      try d.writeTexture(textureBase + 140, ImageView(ms))
      judgeSamples("colour", try fetchSamples(shader, slot: textureBase + 140, samples: 4, before: list), wantSamples,
                   tolerance: 0.01)
    }
    // Depth, with a colour attachment: draw k writes depth v_k to sample k only (the test always passes).
    do {
      let ms = try image(.rgba8, Int32(w), Int32(h), samples: 4, usage: .renderTarget)
      let depth = try image(format, Int32(w), Int32(h), samples: 4, usage: .depthStencilTarget | .sampled)
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: ms, load: .clear(0, 0, 0, 1), store: .discard)],
                                depthStencil: DepthStencilAttachment(image: depth, depthLoad: .clear, depthStore: .store, clearDepth: 0))) { r in
        for k in 0..<4 { r.draw(depthPSOs[k], root: mesh.address + UInt64(192 * k), vertices: 6) }
      }
      try d.writeTexture(textureBase + 141, ImageView(depth, aspects: .depth))
      judgeSamples("depth", try fetchSamples(shader, slot: textureBase + 141, samples: 4, before: list), wantSamples,
                   tolerance: format == .depth16 ? 0.001 : 0.0001)
    }
    // The CTS's shape: no colour attachment, an empty fragment shader, depth 1 into samples 0 and 2 of a depth cleared to 0.
    do {
      let depth = try image(format, Int32(w), Int32(h), samples: 4, usage: .depthStencilTarget | .sampled)
      let one = Rect(x0: 0, y0: 0, x1: Float(w), y1: Float(h), zLeft: 1, zRight: 1, color: [1, 1, 1, 1])
      let whole = try meshBuffer([one], width: Float(w), height: Float(h))
      let pso = try meshPipeline(colors: [], depthFormat: format, depthStencil: DepthStencilState(depthTest: true, depthWrite: true, depthCompare: .always),
                                 multisample: mask(0b0101), fragment: LoinnirShaders.emptyFrag)
      var list = GPUCommandList()
      let counted = f.occlusionQueries ? try d.makeQuerySet(.occlusion, count: 1) : nil
      list.render(RenderingInfo(colors: [], depthStencil: DepthStencilAttachment(image: depth, depthLoad: .clear, depthStore: .store, clearDepth: 0))) { r in
        if let set = counted { r.beginQuery(set, index: 0) }
        r.draw(pso, root: whole.address, vertices: 6)
        if let set = counted { r.endQuery(set, index: 0) }
      }
      try d.writeTexture(textureBase + 142, ImageView(depth, aspects: .depth))
      defer { if let set = counted { d.destroy(set) } }
      judgeSamples("depth, no colour, empty shader, mask 0101", try fetchSamples(shader, slot: textureBase + 142, samples: 4, before: list),
                   [1, 0, 1, 0], tolerance: 0.0001)
      // The CTS also wants the occlusion count of the samples that passed: 64 pixels of 2 samples each.
      if let set = counted {
        let count = try d.results(set, first: 0, count: 1)[0]
        print("loinnir-test: masked samples: the occlusion count of the masked draw is \(count) (want 128)")
        if count != 128 { bad("masked samples: an occlusion count over a draw of 64 pixels under a mask of 2 samples of 4 reads \(count), expected 128") }
      }
    }
  }
}
