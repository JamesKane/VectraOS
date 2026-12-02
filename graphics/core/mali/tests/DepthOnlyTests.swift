// SPDX-License-Identifier: BSD-3-Clause

// The Mali backend's passes and pipelines of depth or stencil alone, over the fake transport: the pass's colour target is an image
// of the device's own that its pipelines write no component of.

import GPUCore
import MaliFakeTransport
import ShaderTestKit
import Testing

@testable import GPUCoreMali

@Suite struct MaliDepthOnly {
  func pipeline(_ gpu: MaliDevice) throws -> GPUPipeline {
    try gpu.makeGraphicsPipeline(GraphicsPipelineDescriptor(
      vertex: bytes(try assemble(Corpus.varyingVertex)), fragment: bytes(try assemble(Corpus.varyingFragment)), colorFormats: [],
      depthStencilFormat: .depth32f, depthStencil: DepthStencilState(depthTest: true, depthWrite: true, depthCompare: .less)))
  }

  @Test func aPipelineWithNoColourFormatIsMade() throws {
    let (gpu, _) = try device()
    _ = try pipeline(gpu)
  }

  @Test func aPassOfDepthAloneDrawsIntoAColourTargetOfItsOwn() throws {
    let (gpu, t) = try device()
    let pso = try pipeline(gpu)
    let depth = try gpu.makeImage(ImageDescriptor(format: .depth32f, width: 64, height: 64, usage: .depthStencilTarget))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [], depthStencil: DepthStencilAttachment(
      view: ImageView(depth), depthLoad: .clear, stencilLoad: .dontCare, depthStore: .store, stencilStore: .store, clearDepth: 1,
      clearStencil: 0))) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    // The pass has a frame buffer of the depth image's size, and its one colour image is the device's scratch.
    let m = PassMemory(t)
    #expect(m.framebuffers(width: 64, height: 64).last != nil)
    #expect(gpu.scratchTargets.count == 1 && gpu.scratchTargets[0].width == 64 && gpu.scratchTargets[0].layers == 1)
    // A second pass of the size makes no other.
    try gpu.graphicsQueue.submit(list, wait: 1, signal: 2)
    #expect(gpu.scratchTargets.count == 1)
  }
}
