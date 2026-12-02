// SPDX-License-Identifier: BSD-3-Clause

// A 2D view of a 3D image: its layers are the slices of its level, and it is an attachment, not a texture.

import Testing

@testable import GPUCore

@Suite struct VolumeSliceViews {
  @Test func slicesOfALevelAreTheLayersOfA2DView() throws {
    let gpu = fullDevice()
    let vol = try image(gpu, .rgba8, 8, 8, depth: 8, mips: 3, dimension: .d3, usage: .renderTarget)
    // Level 0 has 8 slices, level 1 has 4 and level 2 has 2.
    #expect(ImageView(vol, dimension: .d2, baseMip: 0, mipCount: 1, baseLayer: 7, layerCount: 1).attachmentError() == nil)
    #expect(ImageView(vol, dimension: .d2Array, baseMip: 1, mipCount: 1, baseLayer: 1, layerCount: 3).attachmentError() == nil)
    #expect(verdict(ImageView(vol, dimension: .d2, baseMip: 1, mipCount: 1, baseLayer: 4, layerCount: 1).attachmentError()) == "invalid")
    #expect(verdict(ImageView(vol, dimension: .d2Array, baseMip: 2, mipCount: 1, baseLayer: 0, layerCount: 3).attachmentError()) == "invalid")
  }

  @Test func aSliceViewIsNotHeldInTheHeap() throws {
    let gpu = fullDevice()
    let vol = try image(gpu, .rgba8, 8, 8, depth: 8, dimension: .d3, usage: .renderTarget | .sampled)
    let slice = ImageView(vol, dimension: .d2, baseLayer: 2, layerCount: 1)
    #expect(verdict(slice.check(for: .texture, limits: fullLimits)) == "unsupported")
  }
}
