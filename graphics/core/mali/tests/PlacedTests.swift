// SPDX-License-Identifier: BSD-3-Clause

// Placed images on Mali (gpucore(2), "Placed images"): linear with no CRC table, in the memory the application mapped, at the
// pitch the device reports, on the interpreter over the fake transport's memory. What a pass draws into a placed image, and the
// texture unit's reads of one, are the board's to judge (the interpreter runs the transfer kernels, not the passes).

import GPUCore
import MaliCore
import MaliFakeTransport
import Testing
import ValhallInterp

@testable import GPUCoreMali

@Suite struct MaliPlacedImages {
  private func placed(_ usage: ImageUsage = .copySource | .copyDestination | .sampled | .renderTarget, width: Int32 = 10, height: Int32 = 5,
                      mips: UInt32 = 1, layers: UInt32 = 1) -> ImageDescriptor {
    ImageDescriptor(format: .rgba8, width: width, height: height, mipLevels: mips, layers: layers, usage: usage, placed: true)
  }

  @Test func aPlacedImageIsLinearWithNoCRCAndItsPlaneIsTheMemorysAtTheOffset() throws {
    let (gpu, _, _) = try kernelDevice()
    #expect(gpu.limits.features.placedImages)
    #expect(gpu.limits.placedFormats(.rgba8).renderTarget && gpu.limits.placedFormats(.rgba8).sampled)
    #expect(gpu.limits.placedFormats(.rgba8).renderSamples == .one)
    let memory = try gpu.allocate(.upload, bytes: 1 << 16)
    let image = try gpu.makeImage(placed())
    let r = try #require(gpu.images[image.handle])
    #expect(r.layout.kind == .linear && r.crc == nil && r.planeAt == nil)
    let need = try gpu.placedRequirements(image)
    #expect(need.alignment == 64 && need.size == r.layout.arrayStride)
    try gpu.place(image, in: memory, offset: 4096)
    #expect(r.region.address == memory.address + 4096 && r.layout.kind == .linear && r.crc == nil && r.planeAt == nil)
    // The row pitch is a multiple of 64, from the layout.
    let l = try gpu.placedLayout(image, aspect: .color, mip: 0, layer: 0)
    #expect(l.offset == 0 && l.rowPitch == 64 && l.depthPitch % 64 == 0 && l.arrayPitch == r.layout.arrayStride)
    // A view has a plane array of its own, over the placed texels.
    let words = try gpu.viewWords(ImageView(image), use: .texture)
    #expect(words.array != nil)
  }

  @Test func levelsAndLayersAreWhereTheLayoutSaysAndNoCRCWhateverTheUsage() throws {
    let (gpu, _, _) = try kernelDevice()
    let image = try gpu.makeImage(placed(.renderTarget | .copySource, width: 33, height: 9, mips: 3, layers: 2))
    let r = try #require(gpu.images[image.handle])
    #expect(r.crc == nil)
    let a = try gpu.placedLayout(image, aspect: .color, mip: 1, layer: 1)
    let level = r.layout.levels[1]
    #expect(a.offset == r.layout.arrayStride + level.offset && a.rowPitch == level.rowStride && a.rowPitch == 64)
    #expect(try gpu.placedRequirements(image).size == 2 * r.layout.arrayStride)
    #expect(throws: GPUError.self) { try gpu.placedLayout(image, aspect: .color, mip: 3, layer: 0) }
    #expect(throws: GPUError.self) { try gpu.placedLayout(image, aspect: .depth, mip: 0, layer: 0) }
  }

  @Test func texelsWrittenThroughTheMapAtTheReportedPitchAreCopiedOut() throws {
    let (gpu, _, _) = try kernelDevice()
    let memory = try gpu.allocate(.upload, bytes: 1 << 16)
    let image = try gpu.makeImage(placed())
    try gpu.place(image, in: memory, offset: 128)
    let l = try gpu.placedLayout(image, aspect: .color, mip: 0, layer: 0)
    for y in 0..<5 { for x in 0..<10 { for c in 0..<4 {
      memory.pointer!.storeBytes(of: UInt8(truncatingIfNeeded: x * 7 + y * 13 + c + 1), toByteOffset: 128 + l.offset + y * l.rowPitch + x * 4 + c, as: UInt8.self)
    } } }
    let out = try gpu.allocate(.readback, bytes: 10 * 5 * 4)
    var list = GPUCommandList()
    list.copy(image, to: out, regions: [BufferImageRegion(subresource: ImageSubresourceLayers(), imageExtent: Extent3D(width: 10, height: 5))])
    try gpu.run(list, signal: gpu.rule.lastSignalled + 1)
    var wrong = 0
    for y in 0..<5 { for x in 0..<10 { for c in 0..<4 {
      if out.pointer!.load(fromByteOffset: (y * 10 + x) * 4 + c, as: UInt8.self) != UInt8(truncatingIfNeeded: x * 7 + y * 13 + c + 1) { wrong += 1 }
    } } }
    #expect(wrong == 0)
  }

  @Test func whatTheGPUWritesIsReadThroughTheMapAtThePitch() throws {
    let (gpu, _, _) = try kernelDevice()
    let memory = try gpu.allocate(.readback, bytes: 1 << 16)
    let image = try gpu.makeImage(placed(.copySource | .copyDestination))
    try gpu.place(image, in: memory, offset: 0)
    let source = try gpu.allocate(.upload, bytes: 10 * 5 * 4)
    for i in 0..<(10 * 5 * 4) { source.pointer!.storeBytes(of: UInt8(truncatingIfNeeded: i * 3 + 1), toByteOffset: i, as: UInt8.self) }
    var list = GPUCommandList()
    list.copy(source, to: image, regions: [BufferImageRegion(subresource: ImageSubresourceLayers(), imageExtent: Extent3D(width: 10, height: 5))])
    try gpu.run(list, signal: gpu.rule.lastSignalled + 1)
    let l = try gpu.placedLayout(image, aspect: .color, mip: 0, layer: 0)
    var wrong = 0
    for y in 0..<5 { for x in 0..<10 { for c in 0..<4 {
      if memory.pointer!.load(fromByteOffset: l.offset + y * l.rowPitch + x * 4 + c, as: UInt8.self) != UInt8(truncatingIfNeeded: (y * 10 + x) * 4 * 3 + c * 3 + 1) {
        wrong += 1
      }
    } } }
    #expect(wrong == 0)
    // (A clear of an image no pass draws into is a kernel; a render target's is a pass, which the interpreter doesn't run.)
    // A clear fills the texels and leaves the padding of each row alone.
    var clear = GPUCommandList()
    clear.clear(image, color: .float(1, 0, 0, 1))
    try gpu.run(clear, signal: gpu.rule.lastSignalled + 1)
    #expect(memory.pointer!.load(fromByteOffset: 2 * l.rowPitch + 9 * 4, as: UInt8.self) == 255)
    #expect(memory.pointer!.load(fromByteOffset: 2 * l.rowPitch + 9 * 4 + 1, as: UInt8.self) == 0)
  }

  @Test func twoImagesPlacedAtOneOffsetAlias() throws {
    let (gpu, _, _) = try kernelDevice()
    let memory = try gpu.allocate(.readback, bytes: 1 << 16)
    let a = try gpu.makeImage(placed(.copySource | .copyDestination))
    let b = try gpu.makeImage(placed(.copySource))
    try gpu.place(a, in: memory, offset: 256)
    try gpu.place(b, in: memory, offset: 256)
    var list = GPUCommandList()
    list.clear(a, color: .float(0, 1, 0, 1))
    try gpu.run(list, signal: gpu.rule.lastSignalled + 1)
    let out = try gpu.allocate(.readback, bytes: 10 * 5 * 4)
    var copy = GPUCommandList()
    copy.copy(b, to: out, regions: [BufferImageRegion(subresource: ImageSubresourceLayers(), imageExtent: Extent3D(width: 10, height: 5))])
    try gpu.run(copy, signal: gpu.rule.lastSignalled + 1)
    #expect(out.pointer!.load(fromByteOffset: 4 * 11 + 1, as: UInt8.self) == 255)
    #expect(out.pointer!.load(fromByteOffset: 4 * 11, as: UInt8.self) == 0)
  }

  @Test func aPassIntoAPlacedImageInReadbackMemoryIsMaintainedOnTheMemory() throws {
    let (gpu, _, _) = try kernelDevice()
    let memory = try gpu.allocate(.readback, bytes: 1 << 16)
    let image = try gpu.makeImage(placed(.renderTarget | .copySource, width: 16, height: 16))
    try gpu.place(image, in: memory, offset: 0)
    let region = try #require(gpu.memories[memory.handle])
    #expect(region.cached && gpu.images[image.handle]?.region.cached == false)
    let pipeline = try trianglePipeline(gpu)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: image, load: .clear(0, 0, 1, 1))])) { r in r.draw(pipeline, root: 0x1000, vertices: 3) }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: gpu.rule.lastSignalled + 1)
    let buffer = try #require(region.buffer as? FakeBuffer)
    let before = buffer.maintenance
    try gpu.wait(gpu.rule.lastSignalled)
    // The CPU's lines over the memory are dropped once the GPU's pass is seen done, so it reads what the pass wrote.
    #expect(buffer.maintenance > before)
  }

  @Test func placementIsRefusedWhereItCannotBeKept() throws {
    let (gpu, _, _) = try kernelDevice()
    let memory = try gpu.allocate(.upload, bytes: 4096)
    let image = try gpu.makeImage(placed())
    let plain = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 4, height: 4, usage: .sampled))
    #expect(throws: GPUError.self) { try gpu.place(image, in: memory, offset: 32) }  // not a multiple of 64
    #expect(throws: GPUError.self) { try gpu.place(image, in: memory, offset: 4096) }  // no room
    #expect(throws: GPUError.self) { try gpu.place(plain, in: memory, offset: 0) }  // not a placed image
    #expect(throws: GPUError.self) { try gpu.placedRequirements(plain) }
    // A view of an image that isn't placed yet is refused; once it is, a view is made.
    #expect(throws: GPUError.self) { try gpu.viewWords(ImageView(image), use: .texture) }
    try gpu.place(image, in: memory, offset: 0)
    #expect(throws: GPUError.self) { try gpu.place(image, in: memory, offset: 0) }  // once
    _ = try gpu.viewWords(ImageView(image), use: .texture)
  }

  @Test func sparseScanoutAndMultisampleImagesCantBePlaced() throws {
    let (gpu, _, _) = try kernelDevice()
    var sparse = placed()
    sparse.sparse = .binding
    #expect(throws: GPUError.self) { try gpu.makeImage(sparse) }
    #expect(throws: GPUError.self) { try gpu.makeImage(placed(.renderTarget | .scanout, width: 8, height: 8)) }
    var samples = placed()
    samples.samples = 4
    #expect(throws: GPUError.self) { try gpu.makeImage(samples) }
  }
}
