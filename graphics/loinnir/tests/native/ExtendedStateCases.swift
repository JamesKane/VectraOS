// SPDX-License-Identifier: BSD-3-Clause

// loinnir-test's cases for the state a pipeline leaves to commands past the first seven (`DynamicStates.extended`): one pass of
// eleven 4 by 4 tiles drawn with one pipeline whose cull mode, front face, depth test, depth write and compare, rasterizer
// discard, blend enable and equation, and colour write mask are all the pass's, each tile setting them as it needs between
// draws. The colour and depth tiles are judged against what the rules say; the culling ones against each other and a pipeline
// that states its cull mode (which face a winding makes is the hardware's, so the tile that is drawn is not assumed).

import GPUCore
import Sys

extension CoreCases {
  /// Every state the cases' pipeline leaves to the pass, as one value, so a tile sets all of it.
  struct ExtendedValues {
    var cull = CullMode.none
    var front = FrontFace.counterClockwise
    var depthTest = false
    var depthWrite = false
    var compare = CompareOp.always
    var discard = false
    var blend = false
    var mask = ColorMask.all

    static let over = ColorBlendEquation(srcColor: .srcAlpha, dstColor: .oneMinusSrcAlpha, colorOp: .add, srcAlpha: .one,
                                         dstAlpha: .oneMinusSrcAlpha, alphaOp: .add)

    func apply(_ c: inout GPUCommandList, blends: Bool) {
      c.setState(.cullMode(cull))
      c.setState(.frontFace(front))
      c.setState(.depthTest(depthTest))
      c.setState(.depthWrite(depthWrite))
      c.setState(.depthCompare(compare))
      c.setState(.rasterizerDiscard(discard))
      if blends {
        c.setState(.blendEnable(first: 0, [blend]))
        c.setState(.blendEquation(first: 0, [Self.over]))
        c.setState(.writeMask(first: 0, [mask]))
      }
    }
  }

  func extendedStateCases() throws(GPUError) -> Int {
    let culls: DynamicStates = .cullMode | .frontFace | .depthTest | .depthWrite | .depthCompare | .rasterizerDiscard
    let blendStates: DynamicStates = .blendEnable | .blendEquation | .writeMask
    guard f.dynamicStates.contains(culls), f.cullModes, f.rasterizerDiscard, f.depth, let format = depthFormat() else {
      skip("extended dynamic state", "the device doesn't take it")
      return 0
    }
    // The blends are the third extension's states, which a device may not take though it takes the rest.
    let blends = f.dynamicStates.contains(blendStates) && f.generalBlend
    let tiles = 11
    let width = 4 * tiles
    let green = Self.green, blue = Self.blue, red = Self.red
    let rf: [Float] = [1, 0, 0, 1], gf: [Float] = [0, 1, 0, 1]
    // Six vertices a rectangle: 0 red at 0.5, 1 green at 0.6, 2 green at 0.4, 3 green at 0.5, 4 half-transparent red, 5 the left
    // half and 6 the right half (turned the other way) of the tile, green.
    let mesh = try meshBuffer(
      [Rect(x0: 0, y0: 0, x1: 4, y1: 4, zLeft: 0.5, zRight: 0.5, color: rf), Rect(x0: 0, y0: 0, x1: 4, y1: 4, zLeft: 0.6, zRight: 0.6, color: gf),
       Rect(x0: 0, y0: 0, x1: 4, y1: 4, zLeft: 0.4, zRight: 0.4, color: gf), Rect(x0: 0, y0: 0, x1: 4, y1: 4, zLeft: 0.5, zRight: 0.5, color: gf),
       Rect(x0: 0, y0: 0, x1: 4, y1: 4, zLeft: 0.5, zRight: 0.5, color: [1, 0, 0, 0.5]), Rect(x0: 0, y0: 0, x1: 2, y1: 4, color: gf),
       Rect(x0: 2, y0: 0, x1: 4, y1: 4, color: gf, flip: true)], width: 4, height: 4)
    let all: DynamicStates = .cullMode | .frontFace | .depthTest | .depthWrite | .depthCompare | .rasterizerDiscard | .blendEnable
      | .blendEquation | .writeMask
    let pso = try meshPipeline(depthFormat: format, dynamic: all)
    let fixed = try meshPipeline(depthFormat: format, rasterization: RasterizationState(cull: .back))
    let target = try colorTarget(Int32(width), 4)
    let depth = try image(format, Int32(width), 4, usage: .depthStencilTarget)
    var list = GPUCommandList()
    let info = RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 1, 1))],
                             depthStencil: DepthStencilAttachment(image: depth, clearDepth: 1))
    list.render(info) { c in
      func tile(_ i: Int) { c.setViewport(x: Float(i * 4), y: 0, width: 4, height: 4) }
      func draw(_ p: GPUPipeline, _ rect: Int) { c.draw(p, root: mesh.address, vertices: 6, firstVertex: UInt32(6 * rect)) }
      // 0: a write mask of red and green keeps the blue and alpha of what was there.
      tile(0)
      var v = ExtendedValues()
      v.mask = .red | .green
      v.apply(&c, blends: blends)
      draw(pso, 3)
      // 1 and 2: the blend on, the pass's equation (source alpha over), and off.
      tile(1)
      v = ExtendedValues()
      v.blend = true
      v.apply(&c, blends: blends)
      draw(pso, 4)
      tile(2)
      v.blend = false
      v.apply(&c, blends: blends)
      draw(pso, 4)
      // 3, 4 and 5: a depth written by one draw and tested by the next, farther (fails), nearer (passes), and with the test off.
      tile(3)
      v = ExtendedValues()
      v.depthTest = true
      v.depthWrite = true
      v.apply(&c, blends: blends)
      draw(pso, 0)
      v.depthWrite = false
      v.compare = .less
      v.apply(&c, blends: blends)
      draw(pso, 1)
      tile(4)
      v.depthWrite = true
      v.compare = .always
      v.apply(&c, blends: blends)
      draw(pso, 0)
      v.depthWrite = false
      v.compare = .less
      v.apply(&c, blends: blends)
      draw(pso, 2)
      tile(5)
      v.depthWrite = true
      v.compare = .always
      v.apply(&c, blends: blends)
      draw(pso, 0)
      v.depthTest = false
      v.apply(&c, blends: blends)
      draw(pso, 1)
      // 6: green, then a red that is discarded.
      tile(6)
      v = ExtendedValues()
      v.apply(&c, blends: blends)
      draw(pso, 3)
      v.discard = true
      v.apply(&c, blends: blends)
      draw(pso, 0)
      // 7: culled by the pass's cull mode (back, counter-clockwise front); 8: the same by a pipeline that says it.
      tile(7)
      v = ExtendedValues()
      v.cull = .back
      v.apply(&c, blends: blends)
      draw(pso, 5)
      draw(pso, 6)
      tile(8)
      draw(fixed, 5)
      draw(fixed, 6)
      // 9: the other face culled; 10: the back culled with the front face the other way, which is the same.
      tile(9)
      v.cull = .front
      v.apply(&c, blends: blends)
      draw(pso, 5)
      draw(pso, 6)
      tile(10)
      v.cull = .back
      v.front = .clockwise
      v.apply(&c, blends: blends)
      draw(pso, 5)
      draw(pso, 6)
    }
    let px = try readBack(list, target)
    var failed = 0
    func inTile(_ x: Int, _ i: Int) -> Bool { x / 4 == i }
    if blends {
      failed += softJudge("extended state: a write mask of red and green keeps blue and alpha", px, width, 4) { x, _ in
        inTile(x, 0) ? [0, 255, 255, 255] : nil
      }
      failed += softJudge("extended state: blend on over the pass's equation, and off, between draws", px, width, 4, tolerance: 1) { x, _ in
        inTile(x, 1) ? [128, 0, 128, 255] : inTile(x, 2) ? [255, 0, 0, 128] : nil
      }
    }
    failed += softJudge("extended state: depth written, then a farther and a nearer rectangle tested, then no test", px, width, 4) { x, _ in
      inTile(x, 3) ? red : inTile(x, 4) ? green : inTile(x, 5) ? green : nil
    }
    failed += softJudge("extended state: rasterizer discard switched on between draws", px, width, 4) { x, _ in
      inTile(x, 6) ? green : nil
    }
    // The face drawn is the hardware's: one half or the other, not both and not neither, the same under the pipeline's own cull mode.
    let leftDrawn = pixel(px, width, 28, 0) == green
    failed += softJudge("extended state: cull back draws exactly one of two windings", px, width, 4) { x, _ in
      guard inTile(x, 7) else { return nil }
      return (x < 30) == leftDrawn ? green : blue
    }
    failed += softJudge("extended state: the pass's cull mode is the pipeline's own", px, width, 4) { x, y in
      inTile(x, 8) ? pixel(px, width, x - 4, y) : nil
    }
    failed += softJudge("extended state: cull front draws the other winding", px, width, 4) { x, _ in
      guard inTile(x, 9) else { return nil }
      return (x < 38) == leftDrawn ? blue : green
    }
    failed += softJudge("extended state: the front face the other way is the face the other way", px, width, 4) { x, y in
      inTile(x, 10) ? pixel(px, width, x - 4, y) : nil
    }
    _ = red
    return failed
  }
}
