// SPDX-License-Identifier: BSD-3-Clause

// What the GPU can reach besides what a list names (Tail.swift): the vertices before a draw's first and after its last that the
// tiler shades with it are mapped around every buffer; and that no memory goes back while work that may use it is still running.

import GPUCore
import MaliFakeTransport
import ShaderTestKit
import Testing

@testable import GPUCoreMali

@Suite struct TailTests {
  func device(_ t: FakeTransport, few: Bool = true) throws -> MaliDevice {
    t.buffersAreFew = few
    t.growingHeaps = true
    t.keepsSubmits = false
    let gpu = try MaliDevice(transport: t)
    gpu.spinsForCompletion = false
    return gpu
  }

  func depthPipeline(_ gpu: MaliDevice) throws -> GPUPipeline {
    try gpu.makeGraphicsPipeline(GraphicsPipelineDescriptor(
      vertex: bytes(try assemble(Corpus.varyingVertex)), fragment: bytes(try assemble(Corpus.varyingFragment)), colorFormats: [.rgba8],
      depthStencilFormat: .depth32f, depthStencil: DepthStencilState(depthTest: true, depthWrite: true, depthCompare: .less)))
  }

  /// loinnir-test's incremental renders: 12288 draws of six vertices of 32 bytes, the last of which ends with its buffer, a whole
  /// number of pages. The second buffer lies before the hole a big pass's block left, where nothing else was mapped.
  @Test(arguments: [true, false]) func theVerticesAroundADrawAreMapped(few: Bool) throws {
    let t = FakeTransport()
    let gpu = try device(t, few: few)
    gpu.tilerMaxChunks = 1
    let draws = 12288
    for n in 1...2 {
      let mesh = try gpu.allocate(.upload, bytes: draws * 192)
      let pipeline = try depthPipeline(gpu)
      let target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 4096, height: 1920, usage: .renderTarget | .copySource))
      let depth = try gpu.makeImage(ImageDescriptor(format: .depth32f, width: 4096, height: 1920, usage: .depthStencilTarget))
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))],
                                depthStencil: DepthStencilAttachment(image: depth, depthStore: .store, clearDepth: 1))) { r in
        for i in 0..<draws { r.draw(pipeline, root: mesh.address + UInt64(192 * i), vertices: 6) }
      }
      try gpu.run(list, signal: UInt64(n))
      // Six vertices are shaded as eight.
      #expect(t.isMapped(mesh.address + UInt64(192 * (draws - 1)), 8 * 32))
      // Where the first is vertex 3 of its group, the three before it are shaded too.
      #expect(t.isMapped(mesh.address - 3 * 32, 3 * 32))
    }
    #expect(gpu.incrementalPasses == 2)
  }

  @Test func everyKindOfRangeHasZerosAroundItAndGivesThemBack() throws {
    let t = FakeTransport()
    do {
      let gpu = try device(t)
      let big = try gpu.allocate(.upload, bytes: 3 << 20), small = try gpu.allocate(.upload, bytes: 4096)
      let given = try gpu.allocate(.shared, bytes: 4096), read = try gpu.allocate(.readback, bytes: 2 << 20)
      let sparse = try gpu.makeSparseBuffer(bytes: 1 << 20, flags: .binding | .residency)
      t.imports = true
      let imported = try gpu.importHandle(9, intent: .shared, bytes: 8192)
      let image = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 1024, height: 1024, usage: .renderTarget | .scanout))
      for m in [big, small, given, read, sparse, imported] {
        let edge = MaliDevice.tailBytes
        #expect(t.isMapped(m.address, m.size + edge) && t.isMapped(m.address - UInt64(edge), edge))
        #expect(m == small || !t.isMapped(m.address - 1, 1, writing: true))
        // A slice of a shared buffer is followed by its neighbours; a write past any other range faults.
        #expect(t.isMapped(m.address, m.size, writing: true) && (m == small || !t.isMapped(m.address + UInt64(m.size), 1, writing: true)))
      }
      // No two ranges overlap, tails included.
      let all = (t.bound.map { ($0.address, $0.address + UInt64($0.buffer.size)) } + t.readOnly.map { ($0.address, $0.address + UInt64($0.size)) }
        + t.ranges.map { ($0.address, $0.address + UInt64($0.size)) }).sorted { $0.0 < $1.0 }
      for i in 1..<all.count { #expect(all[i - 1].1 <= all[i].0) }
      for m in [big, small, given, read, sparse, imported] { gpu.free(m) }
      gpu.destroy(image)
      #expect(!t.isMapped(big.address - 1, 1) && !t.isMapped(big.address + UInt64(big.size), 1) && !t.isMapped(sparse.address + UInt64(sparse.size), 1))
    }
    #expect(t.readOnly.isEmpty && t.bound.isEmpty && t.created == t.destroyed)
  }

  /// Everything a running pass may use is let go of by the program, and other work asks for memory: nothing goes back until the
  /// pass is done, and then all does. What goes back is overwritten, so a slice used again must have come zeroed.
  @Test func nothingGoesBackWhileWorkThatMayUseItRuns() throws {
    let t = FakeTransport()
    let gpu = try device(t)
    gpu.tilerMaxChunks = 1
    var back: [(address: UInt64, size: Int)] = []
    gpu.onGiveBack = { r in
      back.append((r.address, r.size))
      if r.pool != nil { r.buffer.pointer.initializeMemory(as: UInt8.self, repeating: 0xDB, count: r.size) }
    }
    func pass(_ n: UInt64, draws: Int) throws -> [UInt64] {
      let mesh = try gpu.allocate(.upload, bytes: draws * 192), small = try gpu.allocate(.upload, bytes: 4096)
      var clean = true
      for i in 0..<4096 where small.pointer!.load(fromByteOffset: i, as: UInt8.self) != 0 { clean = false }
      #expect(clean)
      let pipeline = try depthPipeline(gpu)
      let target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 256, height: 256, usage: .renderTarget | .copySource))
      let depth = try gpu.makeImage(ImageDescriptor(format: .depth32f, width: 256, height: 256, usage: .depthStencilTarget))
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))],
                                depthStencil: DepthStencilAttachment(image: depth, depthStore: .store, clearDepth: 1))) { r in
        r.draw(pipeline, root: small.address, vertices: 6)
        for i in 1..<draws { r.draw(pipeline, root: mesh.address + UInt64(192 * i), vertices: 6) }
      }
      try gpu.submit(list, wait: 0, signal: n)
      gpu.free(mesh)
      gpu.free(small)
      gpu.destroy(target)
      gpu.destroy(depth)
      return [mesh.address, small.address]
    }
    _ = try pass(1, draws: 5000)
    #expect(gpu.incrementalPasses == 1)
    back = []
    t.holdsWork = true
    let used = try pass(2, draws: 5000)
    let between = try gpu.allocate(.upload, bytes: 8192)
    #expect(back.isEmpty)
    t.finish()
    gpu.free(between)
    for a in used { #expect(back.contains { $0.address == a }) }
    // The next finds the overwritten places, and must be given zeros.
    t.holdsWork = false
    _ = try pass(3, draws: 5000)
  }
}
