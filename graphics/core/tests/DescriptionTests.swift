// SPDX-License-Identifier: BSD-3-Clause

// The names messages use: one for each format, and the words of an error.

import GPUCore
import Testing

@Test func everyFormatHasANameOfItsOwn() {
  let names = PixelFormat.all.map { $0.description }
  #expect(Set(names).count == PixelFormat.all.count)
  #expect(PixelFormat.bgra8srgb.description == "bgra8srgb")
  #expect(PixelFormat.astcSRGB(.b8x5).description == "astcSRGB8x5")
}

@Test func anErrorSaysItsWords() {
  #expect(GPUError.unsupported("a texture of \(PixelFormat.r8)").description == "unsupported: a texture of r8")
  #expect(GPUError.failed("vkCreateDevice", code: -3).description == "vkCreateDevice failed (-3)")
}
