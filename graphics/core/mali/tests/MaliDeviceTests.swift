// SPDX-License-Identifier: BSD-3-Clause

// The core's Mali backend over a fake transport (D174 section 5): memory and
// images by intent, the pipelines the compiler makes, the render pass of one
// draw as streams on the render group's two queues, the CPU's clears and
// copies, the timeline, and what it refuses in words.

import GPUCore
import MaliFakeTransport
import ShaderTestKit
import Testing

@testable import GPUCoreMali

func bytes(_ words: [UInt32]) -> [UInt8] {
  var out: [UInt8] = []
  for w in words { for i in 0..<4 { out.append(UInt8(truncatingIfNeeded: w >> UInt32(8 * i))) } }
  return out
}

/// A device over the fake transport whose transfer kernels run on the interpreter (KernelRunner.swift).
func device() throws -> (MaliDevice, FakeTransport) {
  let t = FakeTransport()
  let gpu = try MaliDevice(transport: t)
  // A job a stream, so a test reads each step's (ChainTests has the merged form).
  gpu.mergesQueueJobs = false
  // The fake GPU never adds to the chain: the timeline's wait, at once.
  gpu.spinsForCompletion = false
  // Linear images, which the tests read in place (CompressionTests has the tiled ones).
  gpu.tiledTextures = false
  // A pass's tiling and fragment work as a stream on each of two queues, which the tests read apart (ChainTests has the one
  // stream of the default).
  gpu.singleQueuePasses = false
  _ = KernelRunner(gpu, t)
  return (gpu, t)
}

func trianglePipeline(_ gpu: MaliDevice, _ format: PixelFormat = .rgba8) throws -> GPUPipeline {
  try gpu.makeGraphicsPipeline(GraphicsPipelineDescriptor(
    vertex: bytes(try assemble(Corpus.varyingVertex)), fragment: bytes(try assemble(Corpus.varyingFragment)), colorFormats: [format]))
}

/// Whether a render target descriptor the driver wrote names `address`, its rows `rowBytes` apart (08 section 8.4.4, words 8 and 10).
private func names(_ t: FakeTransport, _ address: UInt64, rowBytes: UInt32) -> Bool {
  for words in t.memory where words.count > 10 {
    var i = 0
    while i + 10 < words.count {
      if words[i + 8] == UInt32(truncatingIfNeeded: address), words[i + 10] & 0x7FF_FFFF == rowBytes { return true }
      i += 16
    }
  }
  return false
}

@Suite struct MaliDeviceTests {
  @Test func memoryIsBoundAtAddressesOfTheVMAndMappedWhereTheIntentAllows() throws {
    let (gpu, t) = try device()
    let up = try gpu.allocate(.upload, bytes: 100)
    let dev = try gpu.allocate(.device, bytes: 5000)
    #expect(up.pointer != nil && dev.pointer == nil)
    #expect(up.address & 4095 == 0 && dev.address & 4095 == 0 && dev.address > up.address)
    #expect(t.bound.contains { $0.address == up.address && $0.buffer.size == 4096 })
    #expect(t.bound.contains { $0.address == dev.address && $0.buffer.size == 8192 })
    gpu.free(up)
    // Freed once the work so far has finished: nothing was submitted, so at once.
    #expect(!t.bound.contains { $0.address == up.address })
  }

  @Test func theAddressSpaceEnds() throws {
    let t = FakeTransport()
    t.userRange = 0x10_0000 + 8192 + 2 * UInt64(MaliDevice.tailBytes)
    let gpu = try MaliDevice(transport: t)
    _ = try gpu.allocate(.upload, bytes: 8192)
    #expect(throws: GPUError.self) { try gpu.allocate(.upload, bytes: 1) }
  }

  @Test func whatItCannotDoYetIsRefusedInWords() throws {
    let (gpu, _) = try device()
    #expect(throws: GPUError.self) { try gpu.makeImage(ImageDescriptor(format: .bgra8srgb, width: 4, height: 4, usage: .storage)) }
    #expect(throws: GPUError.self) { try gpu.makeImage(ImageDescriptor(format: .r8, width: 4, height: 4, usage: .renderTarget)) }
    let image = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 4, height: 4, usage: .renderTarget | .copySource))
    // A texture is a sampled image; a storage image has no slot.
    #expect(throws: GPUError.self) { try gpu.writeTexture(0, image) }
    #expect(throws: GPUError.self) { try gpu.writeStorageImage(0, image) }
    #expect(gpu.limits.features.storageImages)
    // The same image attached twice is a pass that can't be made, and nine attachments are past the device's.
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: image, load: .dontCare), Attachment(image: image, load: .dontCare)])) { _ in }
    #expect(throws: GPUError.self) { try gpu.graphicsQueue.submit(list, wait: 0, signal: 1) }
  }

  @Test func aComputeShaderWithDescriptorBuffersIsRefused() throws {
    let (gpu, _) = try device()
    // The core's layout is the heap and a root pointer: no set 0, binding 0.
    #expect(throws: GPUError.self) { try gpu.makeComputePipeline(spirv: bytes(try assemble(Corpus.globalID))) }
    #expect(throws: GPUError.self) { try gpu.makeComputePipeline(spirv: [1, 2, 3]) }
  }

  @Test func aClearOnlyPassFillsTheImageInItsChannelOrder() throws {
    let (gpu, _) = try device()
    let bgra = try gpu.makeImage(ImageDescriptor(format: .bgra8, width: 5, height: 3, usage: .renderTarget | .copySource))
    let out = try gpu.allocate(.readback, bytes: 5 * 3 * 4)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: bgra, load: .clear(1, 0.5, 0, 1))])) { _ in }
    list.copy(bgra, to: out)
    try gpu.run(list, signal: 1)
    let p = out.pointer!.assumingMemoryBound(to: UInt8.self)
    for i in 0..<15 { #expect([p[i * 4], p[i * 4 + 1], p[i * 4 + 2], p[i * 4 + 3]] == [0, 128, 255, 255]) }
    #expect(gpu.completed == 1)
  }

  @Test func copiesGoThroughTheRowsStrideOfTheImage() throws {
    let (gpu, _) = try device()
    let image = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 3, height: 2, usage: .copySource | .copyDestination))
    let up = try gpu.allocate(.upload, bytes: 24)
    let back = try gpu.allocate(.readback, bytes: 24)
    let u = up.pointer!.assumingMemoryBound(to: UInt8.self)
    for i in 0..<24 { u[i] = UInt8(i + 1) }
    var list = GPUCommandList()
    list.copy(up, to: image)
    list.barrier()
    list.copy(image, to: back)
    try gpu.run(list, signal: 1)
    let b = back.pointer!.assumingMemoryBound(to: UInt8.self)
    #expect((0..<24).allSatisfy { b[$0] == UInt8($0 + 1) })
  }

  @Test func aDrawIsARenderPassOnTheFirstTwoQueuesSignallingTheTimeline() throws {
    let (gpu, t) = try device()
    let pipeline = try trianglePipeline(gpu)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget | .copySource))
    let verts = try gpu.allocate(.upload, bytes: 96)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 1, 1))])) { r in
      r.draw(pipeline, root: verts.address, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 7)
    #expect(t.submits.count == 1)
    let s = t.submits[0]
    // One group of three queues: the tiler's, the fragment's and compute's.
    #expect(t.groups[s.group] == [16384, 16384, 16384])
    // The group's first submit starts its three queues, then the pass.
    #expect(s.jobs.map { $0.queue } == [0, 1, 2, 0, 1])
    #expect(s.signals.count == 1 && s.signals[0].value == 7)
    #expect(gpu.completed == 7)
    // The streams are in memory the VM maps, and say something.
    #expect(t.streams.count == 5 && t.streams.allSatisfy { $0.contains { $0 != 0 } })
    // A second pass on the same queues starts them no more.
    try gpu.graphicsQueue.submit(list, wait: 7, signal: 8)
    #expect(t.submits.count == 2 && t.submits[1].group == s.group && t.submits[1].jobs.map { $0.queue } == [0, 1])
    #expect(t.groups.count == 1)
  }

  @Test func theRootPointerIsTheDrawsAndNoTableIsMade() throws {
    let (gpu, t) = try device()
    let pipeline = try trianglePipeline(gpu)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget))
    let verts = try gpu.allocate(.upload, bytes: 96)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.draw(pipeline, root: verts.address, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    // The vertex shader's FAU block holds the root pointer's two words after the viewport's six.
    var found = false
    for words in t.memory {
      for i in 0..<words.count - 1 where UInt64(words[i + 1]) << 32 | UInt64(words[i]) == verts.address { found = true }
    }
    #expect(found)
  }

  @Test func severalDrawsAreOnePassAndTheWrongFormatIsRefusedWithTheTimelineStillMoving() throws {
    let (gpu, t) = try device()
    let pipeline = try trianglePipeline(gpu)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.draw(pipeline, root: 0x1000, vertices: 3)
      r.draw(pipeline, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    #expect(t.submits.count == 1 && t.submits[0].jobs.map { $0.queue } == [0, 1, 2, 0, 1])
    // A pipeline for the wrong format is the caller's mistake, and still raises the value waited for.
    let bgra = try trianglePipeline(gpu, .bgra8)
    var wrong = GPUCommandList()
    wrong.render(RenderingInfo(colors: [Attachment(image: target, load: .dontCare)])) { r in
      r.draw(bgra, root: 0x1000, vertices: 3)
    }
    #expect(throws: GPUError.self) { try gpu.graphicsQueue.submit(wrong, wait: 1, signal: 2) }
    #expect(gpu.completed == 2)
  }

  @Test func anInstancedDrawOfQuadsIsOnePass() throws {
    let (gpu, t) = try device()
    let pipeline = try trianglePipeline(gpu, .bgra8srgb)
    let target = try gpu.makeImage(ImageDescriptor(format: .bgra8srgb, width: 64, height: 64, usage: .renderTarget))
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
      r.draw(pipeline, root: 0x1000, vertices: 6, instances: 500)
    }
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    #expect(t.submits.count == 1)
  }

  @Test func ansRGBTargetsClearIsEncodedAndItsBlendDescriptorSaysSo() throws {
    let (gpu, t) = try device()
    let image = try gpu.makeImage(ImageDescriptor(format: .bgra8srgb, width: 3, height: 2, usage: .renderTarget | .copySource))
    let out = try gpu.allocate(.readback, bytes: 3 * 2 * 4)
    var list = GPUCommandList()
    // Linear 0.5 is 188 encoded (08 section 8.7.2, example 4); alpha is never converted.
    list.render(RenderingInfo(colors: [Attachment(image: image, load: .clear(0.5, 0, 1, 0.5))])) { _ in }
    list.copy(image, to: out)
    try gpu.run(list, signal: 1)
    let p = out.pointer!.assumingMemoryBound(to: UInt8.self)
    for i in 0..<6 { #expect([p[i * 4], p[i * 4 + 1], p[i * 4 + 2], p[i * 4 + 3]] == [255, 0, 188, 128]) }
    // A draw into it: the blend descriptor in the pass's memory has the sRGB bits, and with alpha blending the
    // destination is loaded.
    let blended = try gpu.makeGraphicsPipeline(GraphicsPipelineDescriptor(
      vertex: bytes(try assemble(Corpus.varyingVertex)), fragment: bytes(try assemble(Corpus.varyingFragment)),
      colorFormats: [.bgra8srgb], blend: .alpha))
    var draw = GPUCommandList()
    draw.render(RenderingInfo(colors: [Attachment(image: image, load: .clear(0, 0, 0, 1))])) { r in
      r.draw(blended, root: 0x1000, vertices: 3)
    }
    try gpu.graphicsQueue.submit(draw, wait: 1, signal: 2)
    // Word 0 of the blend descriptor, 0x0E01 (09 example 2): load destination, enable, sRGB, round; word 3 has bit 20.
    var found = false
    for words in t.memory {
      for i in 0..<words.count - 3 where words[i] == 0x0000_0E01 && words[i + 3] == 0x001E_D000 { found = true }
    }
    #expect(found)
  }

  @Test func everyPassNamesTheSameTilerMemoryAndNeverMemoryAnEarlierOneLetGo() throws {
    let (gpu, t) = try device()
    let pipeline = try trianglePipeline(gpu, .bgra8srgb)
    let target = try gpu.makeImage(ImageDescriptor(format: .bgra8srgb, width: 256, height: 256, usage: .renderTarget))
    var heaps: [UInt64] = []
    for n in 1...3 {
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
        r.draw(pipeline, root: 0x1000, vertices: 6, instances: 40)
      }
      try gpu.graphicsQueue.submit(list, wait: UInt64(n - 1), signal: UInt64(n))
      // The heap descriptor's first chunk is in the pass's block; it must be in memory the device still holds.
      let chunk = gpu.tilerHeap!.chunk!
      #expect(t.boundAtSubmit.contains { $0.address == chunk.address && $0.size == Int(MaliDevice.tilerChunkBytes) })
      heaps.append(chunk.address)
    }
    #expect(Set(heaps).count == 1)
  }

  @Test func aDriverThatGrowsTilerHeapsGivesThePassesItsHeapNotOneOfOurs() throws {
    // A pass of half a million points outgrows one chunk: the heap the passes name is the driver's, which answers the tiler's out of
    // memory with more chunks, and it is made once and given back with the device.
    let t = FakeTransport()
    t.growingHeaps = true
    var chunk: UInt64 = 0
    do {
      let gpu = try MaliDevice(transport: t)
      gpu.spinsForCompletion = false
      gpu.singleQueuePasses = false
      _ = KernelRunner(gpu, t)
      let pipeline = try trianglePipeline(gpu, .bgra8srgb)
      let target = try gpu.makeImage(ImageDescriptor(format: .bgra8srgb, width: 256, height: 256, usage: .renderTarget))
      for n in 1...2 {
        var list = GPUCommandList()
        list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
          r.draw(pipeline, root: 0x1000, vertices: 3)
        }
        try gpu.graphicsQueue.submit(list, wait: UInt64(n - 1), signal: UInt64(n))
      }
      #expect(t.heapsMade.count == 1)
      #expect(t.heapsMade.first?.chunkBytes == MaliDevice.tilerChunkBytes && (t.heapsMade.first?.maxChunks ?? 0) > 1)
      #expect(gpu.driverHeap?.chunk == 0x7F00_0000_1000 && gpu.tilerHeap?.chunk == nil)
      // Nothing of ours is bound where the driver's chunk is named: the block names its address.
      chunk = gpu.driverHeap?.chunk ?? 0
      #expect(!t.boundAtSubmit.contains { $0.address == chunk })
    }
    #expect(t.heapsDestroyed == [1])
  }

  /// The driver makes no group again for a context one of whose groups ended, so the device is lost with it.
  @Test func aGroupThatFaultedLosesTheDevice() throws {
    let (gpu, t) = try device()
    let pipeline = try trianglePipeline(gpu)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget | .copySource))
    let out = try gpu.allocate(.readback, bytes: 64 * 64 * 4)
    func list() -> GPUCommandList {
      var l = GPUCommandList()
      l.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
        r.draw(pipeline, root: 0x1000, vertices: 3)
      }
      l.copy(target, to: out)
      return l
    }
    try gpu.run(list(), signal: 1)
    t.groupFault = 2
    // The fault is found when the list's value is waited for: the driver raised it, but the steps never added to the chain.
    #expect(throws: GPUError.lost) { try gpu.run(list(), signal: 2) }
    #expect(gpu.completed == 2 && t.groups.isEmpty)
    t.groupFault = 0
    // Nothing more is submitted, and whoever waits for a later value's sync is let go.
    #expect(throws: GPUError.lost) { try gpu.run(list(), signal: 3) }
    #expect(throws: GPUError.lost) { try gpu.wait(2) }
    #expect(t.submits.count == 2 && t.groups.isEmpty && gpu.completed == 3)
  }

  @Test func readbackMemoryAndATargetOnlyTheCPUReadsAreCachedAndMaintained() throws {
    let (gpu, t) = try device()
    let up = try gpu.allocate(.upload, bytes: 4096)
    let back = try gpu.allocate(.readback, bytes: 64 * 64 * 4)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget | .copySource))
    let both = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget | .copySource | .copyDestination))
    #expect(gpu.memories[up.handle]!.cached == false && gpu.memories[back.handle]!.cached == true)
    #expect(gpu.images[target.handle]!.region.cached == true, "drawn into and copied out of: the CPU only reads it")
    #expect(gpu.images[both.handle]!.region.cached == false, "the CPU writes it too: write-combining")
    func cleans(_ r: Region) -> Int { (r.buffer as! FakeBuffer).maintenance }
    let pipeline = try trianglePipeline(gpu)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 1, 1))])) { r in
      r.draw(pipeline, root: 0x1000, vertices: 3)
    }
    list.copy(target, to: back)
    try gpu.graphicsQueue.submit(list, wait: 0, signal: 1)
    // The copy out is the GPU's: nothing is maintained between the pass and it. Once the CPU has waited for the work, the
    // lines of what the GPU wrote are dropped for the CPU to read.
    #expect(cleans(gpu.images[target.handle]!.region) == 0 && cleans(gpu.memories[back.handle]!) == 0)
    try gpu.wait(1)
    #expect(cleans(gpu.images[target.handle]!.region) >= 1)
    #expect(cleans(gpu.memories[back.handle]!) >= 1)
    #expect(cleans(gpu.memories[up.handle]!) == 0 && cleans(gpu.images[both.handle]!.region) == 0)
    // What is let go is cleaned first, so no dirty line lands on another buffer's pages.
    let before = cleans(gpu.memories[back.handle]!)
    let region = gpu.memories[back.handle]!
    gpu.free(back)
    try gpu.wait(1)
    #expect((region.buffer as! FakeBuffer).maintenance > before || t.destroyed > 0)
  }

  @Test func aScanoutImageIsSharedAsItIsAndNotCachedByTheCPU() throws {
    let (gpu, _) = try device()
    let shown = try gpu.makeImage(ImageDescriptor(format: .bgra8srgb, width: 128, height: 64, usage: .renderTarget | .scanout))
    let plain = try gpu.makeImage(ImageDescriptor(format: .bgra8srgb, width: 128, height: 64, usage: .renderTarget | .copySource))
    // Every linear row is padded to 64 bytes (valhall 05 section 5.5.5): 100 pixels are 400 bytes, laid out in 448, which the
    // display's layer, reading rows of `width * 4` bytes, can't take.
    let odd = try gpu.makeImage(ImageDescriptor(format: .bgra8srgb, width: 100, height: 64, usage: .renderTarget | .scanout))
    #expect(gpu.images[odd.handle]!.rowStride == 448 && gpu.images[plain.handle]!.rowStride == 512)
    #expect(gpu.images[shown.handle]!.region.cached == false, "the CPU never reads it: the GPU and the display share it")
    #expect(gpu.exportHandle(shown) != nil && gpu.exportHandle(shown) != gpu.exportHandle(shown), "a new handle each time")
    #expect(gpu.exportHandle(plain) == nil, "not a scanout image")
    #expect(gpu.exportHandle(odd) == nil, "rows the display could not read as they are")
    #expect((gpu.images[shown.handle]!.region.buffer as! FakeBuffer).exports == 3)
    // A window's export is the mappable one, with its rows as they are, for any width.
    #expect(gpu.exportWindowHandle(odd)?.rowBytes == 448 && gpu.exportWindowHandle(shown)?.rowBytes == 512)
    #expect(gpu.exportWindowHandle(plain) == nil)
    #expect((gpu.images[odd.handle]!.region.buffer as! FakeBuffer).mappableExports == 1)
  }

  @Test func aPassDrawsIntoAnImageTheDisplaysDriverMadeWhereItLies() throws {
    let (gpu, t) = try device()
    t.imports = true
    let image = try gpu.importHandle(5, as: ImageDescriptor(format: .bgra8srgb, width: 100, height: 30, usage: .copySource | .renderTarget), rowBytes: 448)
    let record = gpu.images[image.handle]!
    // The image's pages alone, all of them the GPU's to write.
    #expect(t.bound.contains { $0.address == record.region.address && $0.buffer === record.region.buffer })
    #expect(t.isMapped(record.region.address, 448 * 30, writing: true))
    let pipeline = try trianglePipeline(gpu, .bgra8srgb)
    let verts = try gpu.allocate(.upload, bytes: 96)
    var draw = GPUCommandList()
    draw.render(RenderingInfo(colors: [Attachment(image: image, load: .clear(0, 0, 1, 1))])) { r in
      r.draw(pipeline, root: verts.address, vertices: 3)
    }
    try gpu.graphicsQueue.submit(draw, wait: 0, signal: 1)
    #expect(names(t, record.region.address, rowBytes: 448), "a render target at the image's address with rows of 448 bytes")
    gpu.destroy(image)
  }

  /// Radharc's import of a window's frame: its texture unit and its shaders read it, and a store into it faults.
  @Test func anImportedImageThatIsOnlyReadCantBeWrittenByTheGPU() throws {
    let (gpu, t, runner) = try kernelDevice()
    t.imports = true
    let image = try gpu.importHandle(5, as: ImageDescriptor(format: .bgra8, width: 128, height: 8, usage: .sampled), rowBytes: 512)
    let region = gpu.images[image.handle]!.region
    #expect(t.isMapped(region.address, 4096) && !t.isMapped(region.address, 1, writing: true))
    (region.buffer as! FakeBuffer).pointer.initializeMemory(as: UInt8.self, repeating: 0x5A, count: 4096)
    // The address as a program's pointer: a kernel reads the frame through it, and another that stores there faults and changes nothing.
    let back = try gpu.allocate(.readback, bytes: 4096)
    let theirs = unsafe GPUMemory(handle: gpu.memories.insert(region), address: region.address, pointer: nil, size: 4096, intent: .device)
    var read = GPUCommandList()
    read.copy(theirs, to: back, bytes: 4096)
    try gpu.graphicsQueue.submit(read, wait: 0, signal: 1)
    #expect(back.pointer!.load(as: UInt32.self) == 0x5A5A_5A5A)
    runner.mayFault = true
    var write = GPUCommandList()
    write.fill(theirs, bytes: 4096, value: 0)
    try gpu.graphicsQueue.submit(write, wait: 0, signal: 2)
    #expect(runner.faults.count == 1, "\(runner.faults)")
    #expect(region.buffer.pointer.load(as: UInt32.self) == 0x5A5A_5A5A)
    gpu.destroy(image)
    #expect(!t.isMapped(region.address, 1))
  }

  @Test func aWindowsFrameIsTheGPUsOwnImageWithItsPaddedRows() throws {
    let (gpu, t) = try device()
    #expect(gpu.limits.features.presentDirect)
    // Direct: no staging, nothing added to the list that presents, the window's handle the image's mappable VMO.
    let frame = try gpu.makePresentImage(format: .rgba8, width: 100, height: 30, usage: .renderTarget)
    #expect(frame.isDirect && frame.staging == nil && frame.stridePixels == 112 && frame.bytes == 13440)
    #expect(frame.image.descriptor.usage.contains(.scanout))
    var list = GPUCommandList()
    frame.recordPresent(into: &list)
    #expect(list.isEmpty)
    #expect(frame.exportHandle(gpu) != nil && frame.exportHandle(gpu) != nil)
    let record = gpu.images[frame.image.handle]!
    #expect(record.rowStride == 448 && (record.region.buffer as! FakeBuffer).mappableExports == 2)
    // The pass that draws it names its rows: the render target descriptor's word 10 (08 section 8.4.4) is 448.
    var draw = GPUCommandList()
    let pipeline = try trianglePipeline(gpu)
    let verts = try gpu.allocate(.upload, bytes: 96)
    draw.render(RenderingInfo(colors: [Attachment(image: frame.image, load: .clear(0, 0, 1, 1))])) { r in
      r.draw(pipeline, root: verts.address, vertices: 3)
    }
    try gpu.graphicsQueue.submit(draw, wait: 0, signal: 1)
    #expect(names(t, record.region.address, rowBytes: 448), "a render target at the image's address with rows of 448 bytes")
    // An import of rows 400 bytes apart is refused (05 section 5.5.5, R1.4), and one of rows too short for the width; the
    // window's own 448 is checked as far as the transport (the fake imports nothing).
    #expect(throws: GPUError.unsupported("an imported image of rows 400 bytes apart: a linear plane's rows are a multiple of 64 bytes, at least its width")) {
      try gpu.importHandle(5, as: ImageDescriptor(format: .rgba8, width: 100, height: 30, usage: .sampled), rowBytes: 400)
    }
    #expect(throws: GPUError.unsupported("an imported image of rows 384 bytes apart: a linear plane's rows are a multiple of 64 bytes, at least its width")) {
      try gpu.importHandle(5, as: ImageDescriptor(format: .rgba8, width: 100, height: 30, usage: .sampled), rowBytes: 384)
    }
    #expect(throws: GPUError.unsupported("importing memory")) {
      try gpu.importHandle(5, as: ImageDescriptor(format: .rgba8, width: 100, height: 30, usage: .sampled), rowBytes: 448)
    }
    // The timeline is a counter a window may be given.
    #expect(gpu.timelineHandle() != nil)
    gpu.destroy(frame)
  }

  @Test func theTimelineRulesHoldAndAnEmptyListSignals() throws {
    let (gpu, _) = try device()
    try gpu.graphicsQueue.submit(GPUCommandList(), wait: 0, signal: 3)
    #expect(gpu.completed == 3)
    #expect(throws: GPUError.self) { try gpu.graphicsQueue.submit(GPUCommandList(), wait: 0, signal: 3) }
    try gpu.wait(3)
  }
}
