// SPDX-License-Identifier: BSD-3-Clause

// The Mali backend's passes that keep the contents of several colour attachments (the first pre-frame shader loads them all) and
// of both the depth and the stencil of one image, over the fake transport.

import GPUCore
import MaliFakeTransport
import ShaderTestKit
import Testing

@testable import GPUCoreMali

private func unsupported(_ body: () throws -> Void) -> Bool {
  do { try body() } catch let e as GPUError {
    if case .unsupported = e { return true }
  } catch {}
  return false
}

@Suite struct MaliKeptTargets {
  func pipeline(_ gpu: MaliDevice, targets: Int) throws -> GPUPipeline {
    try gpu.makeGraphicsPipeline(GraphicsPipelineDescriptor(
      vertex: bytes(try assemble(Corpus.varyingVertex)), fragment: bytes(try assemble(Corpus.varyingFragment)),
      colorFormats: [PixelFormat](repeating: .rgba8, count: targets)))
  }

  func targets(_ gpu: MaliDevice, _ n: Int, sizes: [Int32]) throws -> [GPUImage] {
    try (0..<n).map { k in
      try gpu.makeImage(ImageDescriptor(format: .rgba8, width: sizes[k], height: sizes[k], usage: .renderTarget | .copySource))
    }
  }

  @Test func severalKeptColourAttachmentsAreLoadedByOneShader() throws {
    for n in [2, 4] {
      let (gpu, t) = try device()
      let pso = try pipeline(gpu, targets: n)
      let images = try targets(gpu, n, sizes: [64, 64, 64, 64])
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: images.map { Attachment(view: ImageView($0), load: .load) })) { r in
        r.draw(pso, root: 0x1000, vertices: 3)
      }
      try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
      let m = PassMemory(t)
      #expect(m.framebuffers(width: 64, height: 64).last != nil, "\(n) targets")
    }
  }

  @Test func attachmentsOfDifferentSizesAreKeptToo() throws {
    let (gpu, _) = try device()
    let pso = try pipeline(gpu, targets: 2)
    let images = try targets(gpu, 2, sizes: [32, 48])
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: images.map { Attachment(view: ImageView($0), load: .load) })) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
  }

  @Test func keepingOneAttachmentAndClearingAnotherIsRefused() throws {
    let (gpu, _) = try device()
    let pso = try pipeline(gpu, targets: 2)
    let images = try targets(gpu, 2, sizes: [64, 64])
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(view: ImageView(images[0]), load: .load),
                                       Attachment(view: ImageView(images[1]), load: .clear(0, 0, 0, 1))])) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    #expect(unsupported { try gpu.graphicsQueue.submit(list, wait: 0, signal: 1) })
  }

  @Test func bothPlanesOfADepthAndStencilImageAreKept() throws {
    let (gpu, _) = try device()
    let pso = try gpu.makeGraphicsPipeline(GraphicsPipelineDescriptor(
      vertex: bytes(try assemble(Corpus.varyingVertex)), fragment: bytes(try assemble(Corpus.varyingFragment)), colorFormats: [],
      depthStencilFormat: .depth24stencil8, depthStencil: DepthStencilState(depthTest: true, depthWrite: true, depthCompare: .less)))
    let depth = try gpu.makeImage(ImageDescriptor(format: .depth24stencil8, width: 64, height: 64, usage: .depthStencilTarget))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [], depthStencil: DepthStencilAttachment(
      view: ImageView(depth), depthLoad: .load, stencilLoad: .load, depthStore: .store, stencilStore: .store))) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
  }
}
