// SPDX-License-Identifier: BSD-3-Clause

// The Mali backend's 32-bit float colour attachments over the fake transport (valhall 05 section 5.3.6): raw targets as the integer
// formats are, with the descriptor's memory format their own (R32F, RG32F, RGBA32F), a clear in the tile that is the channels' bits,
// a clear draw that is a float draw, a load by the float frame shader, and a blend shader of floats for a partial mask.

import GPUCore
import MaliCore
import MaliFakeTransport
import ShaderTestKit
import Testing

@testable import GPUCoreMali

@Suite struct MaliFloatTargets {
  func pipeline(_ gpu: MaliDevice, _ format: PixelFormat, blends: [ColorBlendAttachment]? = nil) throws -> GPUPipeline {
    try gpu.makeGraphicsPipeline(GraphicsPipelineDescriptor(
      vertex: bytes(try assemble(Corpus.varyingVertex)), fragment: bytes(try assemble(Corpus.varyingFragment)), colorFormats: [format],
      attachmentBlends: blends ?? [.opaque]))
  }

  @Test func theFloatFormatsAreColourAttachmentsThatAreNotBlended() throws {
    let (gpu, _) = try device()
    for f in [PixelFormat.r32float, .rg32float, .rgba32float] {
      let c = gpu.limits.formats(f)
      #expect(c.renderTarget && !c.blendable && c.sampled && c.filterable, "\(f)")
    }
    // The 16-bit floats are not made.
    #expect(!gpu.limits.formats(.rgba16float).renderTarget)
  }

  @Test func theWordsOfTheFormatsAreTheRawOnesOfTheirSize() {
    let rgba = IntegerColour.float32(components: 4), rg = IntegerColour.float32(components: 2), r = IntegerColour.float32(components: 1)
    #expect(rgba.internalFormat == 36 && rgba.writebackFormat == 7 && rgba.tileBytes == 16)
    #expect(rg.internalFormat == 35 && rg.writebackFormat == 5 && r.internalFormat == 34 && r.writebackFormat == 3)
    // R32F 167, RG32F 175 and RGBA32F 191 (05 section 5.2.1), the order RGB1 where the format has fewer than four channels.
    #expect(rgba.memoryFormatWord == 191 << 12 && rg.memoryFormatWord == 175 << 12 | 16 && r.memoryFormatWord == 167 << 12 | 16)
    let one = Float(1).bitPattern, half = Float(0.5).bitPattern, quarter = Float(0.25).bitPattern
    #expect(rgba.clearWords([one, half, quarter, 0]) == [one, half, quarter, 0])
    #expect(rg.clearWords([one, half, quarter, 0]) == [one, half, one, half])
    #expect(r.clearWords([one, half, quarter, 0]) == [one, one, one, one])
    // An integer format's clear is a draw: its tile starts at zero.
    #expect(IntegerColour(components: 4, bits: 32, isSigned: false).clearWords([1, 2, 3, 4]) == [0, 0, 0, 0])
  }

  @Test func aFloatTargetIsRawWithItsOwnMemoryFormatAndItsClearInTheTile() throws {
    let (gpu, t) = try device()
    let pso = try pipeline(gpu, .rgba32float)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba32float, width: 64, height: 64, usage: .renderTarget | .copySource | .sampled))
    #expect(gpu.images[target.handle]!.crc == nil)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(1, 0.5, 0.25, 0.75))])) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    let m = PassMemory(t)
    let fbd = try #require(m.framebuffers(width: 64, height: 64).last)
    let rt = fbd + 128
    let w0 = try #require(m.word(rt)), w1 = try #require(m.word(rt + 4))
    #expect(w0 >> 26 == 36, "RAW128 in the tile buffer")
    #expect(w1 >> 3 & 31 == 7, "RAW128 on writeback")
    #expect(w1 >> 16 & 0xFFF == 0x688 && w1 & 1 << 15 == 0, "the identity swizzle, no dithering")
    let want = [Float(1), 0.5, 0.25, 0.75].map { $0.bitPattern }
    for i in 0..<4 { #expect(m.word(rt + UInt64(4 * (12 + i))) == want[i], "clear word \(i)") }
    var found = false
    for b in m.blocks {
      for i in 0..<max(b.words.count - 3, 0) where b.words[i + 2] == (1 | 3 << 3) && b.words[i + 3] == 191 << 12 { found = true }
    }
    #expect(found, "an opaque blend descriptor of RGBA32F")
  }

  @Test func aFloatClearOfAFloatTargetIsAFloatDrawAndAnIntegerOneIsInvalid() throws {
    let (gpu, t) = try device()
    let target = try gpu.makeImage(ImageDescriptor(format: .rg32float, width: 64, height: 64, usage: .renderTarget | .copySource))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.clearAttachments([.color(index: 0, .float(0.5, 2, 0, 0))], rects: [ClearRect(x: 0, y: 0, width: 64, height: 64)])
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    var pushed = false
    for b in PassMemory(t).blocks where b.words.contains(Float(0.5).bitPattern) && b.words.contains(Float(2).bitPattern) { pushed = true }
    #expect(pushed, "the float's bits are pushed")
    var bad = GPUCommandList()
    bad.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.clearAttachments([.color(index: 0, .uint(1, 0, 0, 0))], rects: [ClearRect(x: 0, y: 0, width: 64, height: 64)])
    }
    #expect(throws: GPUError.self) { try gpu.graphicsQueue.submit(bad, wait: 0, signal: 2) }
  }

  @Test func aKeptFloatTargetIsLoadedByTheFloatFrameShaderAndAMaskIsABlendShaderOfFloats() throws {
    let (gpu, _) = try device()
    let pso = try pipeline(gpu, .rgba32float)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba32float, width: 64, height: 64, usage: .renderTarget | .copySource | .sampled))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .load)])) { r in
      r.draw(pso, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    #expect(gpu.frameShaders[0] != nil && gpu.frameShaders[10] == nil && gpu.frameShaders[11] == nil, "the float preload")
    // A logic operation does not apply to it; a partial mask is a blend shader that keeps the destination's other channels.
    let masked = try pipeline(gpu, .rgba32float, blends: [ColorBlendAttachment(writeMask: .red | .blue)])
    var second = GPUCommandList()
    second.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in r.draw(masked, root: 0x1000, vertices: 3) }
    try gpu.graphicsQueue.submit(second, wait: 0, signal: 2)
    #expect(gpu.blendShaders.count == 1 && gpu.blendShaders[0].spec.integer?.isFloat == true && gpu.blendShaders[0].shader.loadsDestination)
  }
}
