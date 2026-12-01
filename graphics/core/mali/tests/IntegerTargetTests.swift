// SPDX-License-Identifier: BSD-3-Clause

// The Mali backend's pure integer colour attachments over the fake transport (valhall 05 section 5.3.6, 08 sections 8.4 and 8.7,
// 09 section 9.6.2): a raw render target and an Opaque blend descriptor naming the format's own texel format; the clears of an integer
// attachment are draws of an integer shader; a load reads the image as an integer texture; what needs a blend shader is refused.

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

@Suite struct MaliIntegerTargets {
  func pipeline(_ gpu: MaliDevice, _ format: PixelFormat, blends: [ColorBlendAttachment]? = nil, logic: LogicOp? = nil) throws -> GPUPipeline {
    try gpu.makeGraphicsPipeline(GraphicsPipelineDescriptor(
      vertex: bytes(try assemble(Corpus.varyingVertex)), fragment: bytes(try assemble(Corpus.varyingFragment)), colorFormats: [format],
      attachmentBlends: blends ?? [.opaque], logicOp: logic))
  }

  @Test func theIntegerFormatsAreDrawnIntoAsRawTargets() throws {
    let (gpu, t) = try device()
    let pso = try pipeline(gpu, .rg16sint)
    let target = try gpu.makeImage(ImageDescriptor(format: .rg16sint, width: 64, height: 64, usage: .renderTarget | .copySource))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    let m = PassMemory(t)
    let fbd = try #require(m.framebuffers(width: 64, height: 64).last)
    let rt = fbd + 128
    let w0 = try #require(m.word(rt)), w1 = try #require(m.word(rt + 4))
    #expect(w0 >> 26 == 34, "RAW32 in the tile buffer")
    #expect(w1 >> 3 & 31 == 3, "RAW32 on writeback")
    #expect(w1 >> 8 & 15 == 2, "linear")
    #expect(w1 >> 16 & 0xFFF == 0x688 && w1 & 1 << 15 == 0, "the identity swizzle, no dithering")
    #expect(m.pair(rt + 32) == gpu.images[target.handle]!.region.address)
    // 64 pixels of 4 bytes, a row stride of 256.
    #expect(m.word(rt + 40) == 256, "row stride word: \(String(describing: m.word(rt + 40)))")
    for i in 12...15 { #expect(m.word(rt + UInt64(4 * i)) == 0) }
  }

  @Test func theBlendDescriptorIsOpaqueWithTheFormatsOwnTexelFormat() throws {
    let (gpu, t) = try device()
    let pso = try pipeline(gpu, .rgba8uint)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8uint, width: 64, height: 64, usage: .renderTarget | .copySource))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    let draw = try #require(runs(t.streams.last(where: { runs($0).count > 0 }) ?? []).last)
    let m = PassMemory(t)
    // The blend register: the array's address and a count of one; the descriptor: Opaque, four components, RT 0, RGBA8UI (index 155).
    let array = UInt64(draw.registers[56]) & ~0xF | UInt64(draw.registers[57]) << 32
    _ = array
    var found = false
    for b in m.blocks {
      for i in 0..<max(b.words.count - 3, 0) where b.words[i + 2] == (1 | 3 << 3) && b.words[i + 3] == 155 << 12 { found = true }
    }
    #expect(found, "an opaque blend descriptor of RGBA8UI")
  }

  @Test func anIntegerClearIsADrawOfTheIntegerShader() throws {
    let (gpu, t) = try device()
    let target = try gpu.makeImage(ImageDescriptor(format: .r8uint, width: 64, height: 64, usage: .renderTarget | .copySource))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.clearAttachments([.color(index: 0, .uint(200, 0, 0, 1))], rects: [ClearRect(x: 0, y: 0, width: 64, height: 64)])
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    let draws = runs(t.streams.last(where: { runs($0).count > 0 }) ?? [])
    #expect(draws.count == 1)
    // The push words hold the integer's bits (word 0: 200), not a float's.
    var pushed = false
    for b in PassMemory(t).blocks where b.words.contains(200) { pushed = true }
    #expect(pushed)
  }

  @Test func aSignedClearKeepsTheTwosComplementBits() throws {
    let (gpu, t) = try device()
    let target = try gpu.makeImage(ImageDescriptor(format: .r16sint, width: 64, height: 64, usage: .renderTarget | .copySource))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.clearAttachments([.color(index: 0, .sint(-5, 0, 0, 0))], rects: [ClearRect(x: 0, y: 0, width: 64, height: 64)])
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    var pushed = false
    for b in PassMemory(t).blocks where b.words.contains(UInt32(bitPattern: -5)) { pushed = true }
    #expect(pushed)
  }

  @Test func aClearOfTheWrongClassIsInvalid() throws {
    let (gpu, _) = try device()
    let target = try gpu.makeImage(ImageDescriptor(format: .r8uint, width: 64, height: 64, usage: .renderTarget | .copySource))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.clearAttachments([.color(index: 0, .float(1, 0, 0, 1))], rects: [ClearRect(x: 0, y: 0, width: 64, height: 64)])
    }
    #expect(throws: GPUError.self) { try gpu.graphicsQueue.submit(list, wait: 0, signal: 1) }
  }

  @Test func aKeptIntegerTargetIsLoadedByAnIntegerFrameShader() throws {
    let (gpu, t) = try device()
    let pso = try pipeline(gpu, .rgba16uint)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba16uint, width: 64, height: 64, usage: .renderTarget | .copySource | .sampled))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .load)])) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    let m = PassMemory(t)
    let fbd = try #require(m.framebuffers(width: 64, height: 64).last)
    let w0 = try #require(m.word(fbd))
    #expect(w0 & 7 != 0, "a colour pre-frame shader")
    let rt = fbd + 128
    #expect(m.word(rt)! >> 26 == 35 && m.word(rt + 4)! >> 3 & 31 == 5, "RAW64")
    #expect(gpu.frameShaders[11] == nil && gpu.frameShaders[10] != nil, "the unsigned integer preload")
  }

  @Test func aPartialMaskOrALogicOperationOnAnIntegerTargetIsMadeAsABlendShader() throws {
    let (gpu, _) = try device()
    let partial = ColorBlendAttachment(writeMask: .red | .green)
    _ = try pipeline(gpu, .rg16uint, blends: [partial])
    _ = try pipeline(gpu, .r32sint, logic: .xor)
    // (A blend equation on an integer target is the core's to refuse: no integer format is blendable.)
    _ = try pipeline(gpu, .rgba8, blends: [ColorBlendAttachment.alphaOver])
    // A draw under a mask makes the shader of the raw tile, once.
    let pso = try pipeline(gpu, .rgba8uint, blends: [ColorBlendAttachment(writeMask: .red | .blue)])
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8uint, width: 64, height: 64, usage: .renderTarget | .copySource))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    #expect(gpu.blendShaders.count == 1 && gpu.blendShaders[0].spec.integer != nil && gpu.blendShaders[0].shader.loadsDestination)
  }

  @Test func anIntegerTargetHasNoTransactionEliminationTable() throws {
    let (gpu, _) = try device()
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8uint, width: 64, height: 64, usage: .renderTarget | .copySource))
    #expect(gpu.images[target.handle]!.crc == nil)
    #expect(gpu.images[target.handle]!.layout.kind == .linear)
  }
}
