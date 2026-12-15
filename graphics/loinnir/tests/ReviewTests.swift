// SPDX-License-Identifier: BSD-3-Clause

// What the component review of Loinnir found (docs/review.md), each a check of what loinnir(2) says, on the core's fake
// device (no GPU, so these run on every host). Each of these fails today.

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
    gpu.free(old)
    let next = try gpu.texture(.rgba8, width: 8, height: 8)
    #expect(next.index == old.index)  // the slot is reused: the premise
    let handle = try #require(gpu.textures[next.index]).handle
    gpu.free(old)  // the stale copy
    #expect(fake.live.contains(handle), "freeing a stale Texture destroyed the live texture that reused its slot")
  }

  /// loinnir(2): `sampled: false` "needs no heap slot". Resources.swift texture(): it takes one from the same numbering, so
  /// targets that are never sampled (a window's ring of three, every offscreen target) use up the heap's slots.
  @Test func unsampledTexturesLeaveTheHeapsSlotsToSampledOnes() throws {
    var l = FakeDevice.fullLimits()
    l.heapTextures = 2
    let (gpu, _) = try loinnir(l)
    for _ in 0..<2 { _ = try gpu.texture(.rgba8, width: 8, height: 8, renderTarget: true, sampled: false) }
    #expect(throws: Never.self) { _ = try gpu.texture(.rgba8, width: 8, height: 8) }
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
  }

  /// Gpucontext.swift LoinnirError.init: device loss and running out of memory become `.unsupported` strings, so a caller
  /// cannot tell "this GPU can't" (fall back) from "this GPU is gone" (rebuild everything) or "out of memory" (free and retry).
  @Test func deviceLossAndOutOfMemoryAreNotReportedAsUnsupported() {
    #expect(LoinnirError(GPUError.lost) != LoinnirError.unsupported("the GPU was lost"))
    #expect(LoinnirError(GPUError.outOfMemory("texture")) != LoinnirError.unsupported("out of memory: texture"))
  }

  /// Resources.swift texture(): `scanout` is honoured only for a target that is rendered into and never sampled; for any other
  /// combination it is dropped without a word, and `exportVMO` later returns nil with nothing to say why.
  @Test func scanoutIsHonouredOrRefusedNeverIgnored() throws {
    let (gpu, _) = try loinnir()
    var made: Texture?
    var refused = false
    do { made = try gpu.texture(.bgra8, width: 8, height: 8, renderTarget: true, sampled: true, scanout: true) } catch { refused = true }
    if let t = made {
      let usage = try #require(gpu.textures[t.index]).descriptor.usage
      #expect(usage.contains(.scanout))
    } else {
      #expect(refused)
    }
  }
}
