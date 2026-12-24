// SPDX-License-Identifier: BSD-3-Clause

// Small regions share buffers where the transport has few (Pool.swift): what they cost, that they are apart, zeroed and given back, and that
// what another process is given shares with nothing.

import GPUCore
import MaliFakeTransport
import ShaderTestKit
import Testing

@testable import GPUCoreMali

@Suite struct PoolTests {
  func device(_ t: FakeTransport) throws -> MaliDevice {
    t.buffersAreFew = true
    t.keepsSubmits = false
    let gpu = try MaliDevice(transport: t)
    gpu.spinsForCompletion = false
    return gpu
  }

  @Test func smallMemoriesShareABufferAndAreApart() throws {
    let t = FakeTransport()
    let gpu = try device(t)
    var all: [GPUMemory] = []
    let before = t.created - t.destroyed
    for i in 0..<200 {
      let m = try gpu.allocate(.upload, bytes: 5000)
      m.pointer!.initializeMemory(as: UInt8.self, repeating: UInt8(i), count: 5000)
      all.append(m)
    }
    // The one, and the zeros that follow every buffer.
    #expect(t.created - t.destroyed - before == 2)
    for i in 0..<200 {
      let first = all[i].pointer!.load(as: UInt8.self), last = all[i].pointer!.load(fromByteOffset: 4999, as: UInt8.self)
      #expect(first == UInt8(i) && last == UInt8(i) && all[i].address % 4096 == 0)
      // The GPU's address and the CPU's name the same place of the one buffer.
      #expect(all[i].address - all[0].address == UInt64(all[i].pointer! - all[0].pointer!))
    }
    for m in all { gpu.free(m) }
  }

  @Test func aPlaceUsedBeforeComesZeroed() throws {
    let gpu = try device(FakeTransport())
    let keep = try gpu.allocate(.upload, bytes: 4096)
    let a = try gpu.allocate(.upload, bytes: 8192)
    a.pointer!.initializeMemory(as: UInt8.self, repeating: 0xEE, count: 8192)
    let at = a.address
    gpu.free(a)
    let b = try gpu.allocate(.upload, bytes: 12288)
    #expect(b.address == at)
    var dirty = 0
    for i in 0..<12288 where b.pointer!.load(fromByteOffset: i, as: UInt8.self) != 0 { dirty += 1 }
    #expect(dirty == 0)
    gpu.free(b)
    gpu.free(keep)
  }

  @Test func whatIsGivenAwaySharesNoBuffer() throws {
    let t = FakeTransport()
    let gpu = try device(t)
    let small = try gpu.allocate(.upload, bytes: 4096)
    #expect(gpu.exportHandle(small) == nil)
    var before = t.created
    let shared = try gpu.allocate(.shared, bytes: 4096)
    #expect(t.created == before + 1 && gpu.exportHandle(shared) != nil)
    before = t.created
    let shown = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget | .scanout))
    #expect(t.created == before + 1 && gpu.exportWindowHandle(shown) != nil)
    #expect(t.bound.contains { $0.address == shared.address && $0.buffer.size == 4096 })
    gpu.free(shared)
    gpu.destroy(shown)
  }

  @Test func everyChunkGoesWithTheDevice() throws {
    let t = FakeTransport()
    do {
      let gpu = try device(t)
      var held: [GPUMemory] = []
      // More than two chunks' worth, then nothing: one chunk of the kind is kept.
      for _ in 0..<12 { held.append(try gpu.allocate(.device, bytes: 1 << 20)) }
      let most = t.created - t.destroyed
      for m in held { gpu.free(m) }
      #expect(t.created - t.destroyed == most - 2)
      _ = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget | .sampled))
    }
    #expect(t.created == t.destroyed)
  }

  @Test func aFrameLoopOverPooledMemoryHoldsFewBuffers() throws {
    let t = FakeTransport()
    let gpu = try device(t)
    let memory = try gpu.allocate(.upload, bytes: 4096)
    let pipeline = try trianglePipeline(gpu)
    var images: [GPUImage] = []
    for _ in 0..<32 { images.append(try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget | .sampled))) }
    for n in 1...64 {
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: images[n % 32], load: .clear(0, 0, 0, 1))])) { r in
        r.draw(pipeline, root: memory.address, vertices: 3)
      }
      try gpu.run(list, signal: UInt64(n))
    }
    print("live buffers, pooled: 32 targets and 64 frames, \(t.created - t.destroyed)")
    #expect(t.created - t.destroyed < 16)
  }
}
