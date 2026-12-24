// SPDX-License-Identifier: BSD-3-Clause

// What the component review of Loinnir found (docs/review.md), each a check of what loinnir(2) says, on the core's fake
// device (no GPU, so these run on every host). They failed before the fixes.

import GPUCore
import Testing

@testable import Loinnir

private func loinnir(_ limits: DeviceLimits = FakeDevice.fullLimits()) throws -> (Loinnir, FakeDevice) {
  let fake = FakeDevice(limits: limits)
  return (try Loinnir(gpu: GPUContext(core: fake)), fake)
}

@Suite struct ReviewLoinnirTests {
  /// resources.swift free(_ texture:): a `Texture` is its heap index and nothing else, so a copy kept past `free` names whichever
  /// texture took the slot next, and freeing it again destroys that one (and drawing "to" it draws into that one).
  @Test func aFreedTextureValueDoesNotNameTheNextTextureInItsSlot() throws {
    let (gpu, fake) = try loinnir()
    let old = try gpu.texture(.rgba8, width: 8, height: 8)
    #expect(gpu.free(old))
    let next = try gpu.texture(.rgba8, width: 8, height: 8)
    #expect(next.table == old.table)  // the place is reused: the premise
    let handle = try #require(gpu.textures.image(next)).handle
    #expect(!gpu.free(old))  // the stale copy: refused
    #expect(fake.live.contains(handle), "freeing a stale Texture destroyed the live texture that reused its place")
    var cmd = try gpu.commands()
    #expect(throws: LoinnirError.staleTexture) { try cmd.render(to: .texture(old)) { _ in } }
    let memory = try gpu.alloc(.readback, bytes: 256)
    #expect(throws: LoinnirError.staleTexture) { try cmd.copy(old, to: memory) }
    #expect(throws: LoinnirError.staleTexture) { try cmd.copy(memory, to: old) }
    #expect(gpu.free(next))
  }

  /// loinnir(2): `sampled: false` "needs no heap slot". Resources.swift texture(): it takes one from the same numbering, so
  /// targets that are never sampled (a window's ring of three, every offscreen target) use up the heap's slots.
  @Test func unsampledTexturesLeaveTheHeapsSlotsToSampledOnes() throws {
    var l = FakeDevice.fullLimits()
    l.heapTextures = 2
    let (gpu, _) = try loinnir(l)
    for _ in 0..<2 { _ = try gpu.texture(.rgba8, width: 8, height: 8, renderTarget: true, sampled: false) }
    let sampled = try gpu.texture(.rgba8, width: 8, height: 8)
    #expect(sampled.heapIndex == 0 && sampled.isSampled)
  }

  /// Resources.swift importTexture: `stride` is taken as given. A stride under the width, or not positive, makes rows overlap
  /// (or a negative row pitch); the device is asked to sample it, and a pitch too short for the width is the caller's bug that
  /// this call should refuse with `.unsupported`/an error rather than hand to the driver.
  @Test func importTextureRefusesARowPitchShorterThanTheWidth() throws {
    let (gpu, fake) = try loinnir()
    #expect(throws: LoinnirError.self) {
      _ = try gpu.importTexture(7, format: .bgra8, width: 64, height: 8, stride: 8)
    }
    #expect(throws: LoinnirError.self) {
      _ = try gpu.importTexture(7, format: .bgra8, width: 64, height: 8, stride: -64)
    }
    #expect(fake.imported.isEmpty, "the device was handed a row pitch the image doesn't fit in")
    // A one-byte format keeps its size: rows of 64 pixels are 64 bytes, not 256.
    let r8 = try gpu.importTexture(7, format: .r8, width: 64, height: 8, stride: 64)
    #expect(r8.format == .r8)
  }

  /// loinnir(2): `importTarget` is drawn into where it lies, by no heap slot, and is another process's memory to the end.
  @Test func anImportedTargetIsDrawnIntoWithoutAHeapSlot() throws {
    let (gpu, fake) = try loinnir()
    let t = try gpu.importTarget(7, format: .bgra8srgb, width: 100, height: 8, stride: 112)
    #expect(!t.isSampled && fake.imported.count == 1)
    let d = try #require(gpu.textures.image(t)).descriptor
    #expect(d.usage.contains(.renderTarget) && !d.usage.contains(.sampled) && d.width == 100)
    var cmd = try gpu.commands()
    try cmd.render(to: .texture(t)) { _ in }
    _ = try gpu.submit(cmd)
    #expect(try gpu.texture(.rgba8, width: 8, height: 8).heapIndex == 0)
    #expect(gpu.free(t))
    #expect(throws: LoinnirError.self) { _ = try gpu.importTarget(7, format: .bgra8srgb, width: 100, height: 8, stride: 99) }
    var l = FakeDevice.fullLimits()
    l.features.importHandle = false
    let (none, asked) = try loinnir(l)
    #expect(throws: LoinnirError.self) { _ = try none.importTarget(7, format: .bgra8srgb, width: 100, height: 8, stride: 112) }
    #expect(asked.imported.isEmpty)
  }

  /// Gpucontext.swift LoinnirError.init: device loss and running out of memory become `.unsupported` strings, so a caller
  /// cannot tell "this GPU can't" (fall back) from "this GPU is gone" (rebuild everything) or "out of memory" (free and retry).
  @Test func deviceLossAndOutOfMemoryAreNotReportedAsUnsupported() {
    #expect(LoinnirError(GPUError.lost) == LoinnirError.lost)
    #expect(LoinnirError(GPUError.outOfMemory("texture")) == LoinnirError.outOfMemory("texture"))
    #expect(LoinnirError(GPUError.noLoader) == LoinnirError.vulkan(.noLoader))
    #expect(LoinnirError(GPUError.noDevice("no Vulkan loader")) == LoinnirError.unsupported("no Vulkan loader"))
  }

  /// Resources.swift texture(): `scanout` is honoured only for a target that is rendered into and never sampled; for any other
  /// combination it is dropped without a word, and `exportVMO` later returns nil with nothing to say why.
  @Test func scanoutIsHonouredOrRefusedNeverIgnored() throws {
    let (gpu, _) = try loinnir()
    #expect(throws: LoinnirError.self) {
      _ = try gpu.texture(.bgra8, width: 8, height: 8, renderTarget: true, sampled: true, scanout: true)
    }
    #expect(throws: LoinnirError.self) { _ = try gpu.texture(.bgra8, width: 8, height: 8, renderTarget: false, sampled: false, scanout: true) }
    let t = try gpu.texture(.bgra8, width: 8, height: 8, renderTarget: true, sampled: false, scanout: true)
    #expect(try #require(gpu.textures.image(t)).descriptor.usage.contains(.scanout))
    #expect(!t.isSampled)
  }

  /// A texture's heap slot is its own: one that is freed hands its slot on once the GPU is past, and a heap with no slot
  /// left is `.outOfMemory`.
  @Test func aFullHeapIsOutOfMemory() throws {
    var l = FakeDevice.fullLimits()
    l.heapTextures = 1
    let (gpu, _) = try loinnir(l)
    _ = try gpu.texture(.rgba8, width: 8, height: 8)
    #expect(throws: LoinnirError.outOfMemory("the texture heap is full")) { _ = try gpu.texture(.rgba8, width: 8, height: 8) }
  }
}
