// SPDX-License-Identifier: BSD-3-Clause

// The rules of placed images (Placed.swift): not sparse, not shown, one sample, a device that says it has them, and the
// formats and usages of the placed table, not the optimal one's.

import Testing

@testable import GPUCore

@Suite struct PlacedImageRules {
  private func placed(_ f: PixelFormat = .rgba8, usage: ImageUsage = .sampled | .renderTarget | .copySource) -> ImageDescriptor {
    ImageDescriptor(format: f, width: 16, height: 16, usage: usage, placed: true)
  }

  @Test func aPlacedImageIsMadeWhereTheDeviceHasThemAndRefusedWhereItHasNot() throws {
    #expect(verdict(placed().check(limits: fullLimits)) == "ok")
    #expect(verdict(placed().check(limits: without { $0.placedImages = false })) == "unsupported")
    // A device that keeps the defaults refuses placing, requirements and layout alike.
    let plain = FakeDevice()
    #expect(verdict(placed().check(limits: plain.limits)) == "unsupported")
    let image = GPUImage(handle: 1, descriptor: placed())
    let memory = try plain.allocate(.upload, bytes: 64)
    #expect(throws: GPUError.self) { try plain.placedRequirements(image) }
    #expect(throws: GPUError.self) { try plain.placedLayout(image, aspect: .color, mip: 0, layer: 0) }
    #expect(throws: GPUError.self) { try plain.place(image, in: memory, offset: 0) }
  }

  @Test func sparseShownAndMultisampledImagesAreNotPlaced() {
    var sparse = placed()
    sparse.sparse = .binding
    #expect(verdict(sparse.check(limits: fullLimits)) == "invalid")
    #expect(verdict(placed(usage: .scanout | .renderTarget).check(limits: fullLimits)) == "invalid")
    var samples = placed()
    samples.samples = 4
    #expect(verdict(samples.check(limits: fullLimits)) == "invalid")
    // (the rules hold even where the device has no placed images: they are about the shape)
    #expect(verdict(sparse.check(limits: without { $0.placedImages = false })) == "invalid")
  }

  @Test func aPlacedImageIsJudgedByThePlacedFormatsNotTheOptimalOnes() {
    var l = fullLimits
    var c = l.placedFormats(.rgba8)
    c.renderTarget = false
    l.setPlacedFormat(.rgba8, c)
    #expect(verdict(placed().check(limits: l)) == "unsupported")
    #expect(verdict(placed(usage: .sampled).check(limits: l)) == "ok")
    // The same image, not placed, still draws.
    var optimal = placed()
    optimal.placed = false
    #expect(verdict(optimal.check(limits: l)) == "ok")
    // A format the placed table doesn't list is refused, listed in the optimal table or not.
    l.placedFormatTable.removeAll { $0.format == .rgba16float }
    #expect(verdict(placed(.rgba16float).check(limits: l)) == "unsupported")
    #expect(l.placedFormats(.rgba16float) == FormatCapabilities())
  }
}
