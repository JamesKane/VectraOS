// SPDX-License-Identifier: BSD-3-Clause

// Pure integer colour targets against valhall 05 section 5.3.6 (raw tile formats), 08 sections 8.4.2 and 8.8.3 (internal and
// writeback formats, the tile bytes) and 09 sections 9.6.2 and 9.10 (the blend descriptor's memory format).

import MaliCore
import Testing

private let r8ui = IntegerColour(components: 1, bits: 8, isSigned: false)
private let rg16i = IntegerColour(components: 2, bits: 16, isSigned: true)
private let rgba8ui = IntegerColour(components: 4, bits: 8, isSigned: false)
private let rgba32i = IntegerColour(components: 4, bits: 32, isSigned: true)
private let r32ui = IntegerColour(components: 1, bits: 32, isSigned: false)

@Test func anIntegerTargetsTileBytesAreItsMemoryBytesRoundedUpToAPowerOfTwo() {
  // 08 section 8.8.3's examples: R8I 1, RG8I 2, RGBA8I 4, RGBA16I 8, RGBA32 16.
  #expect(IntegerColour(components: 1, bits: 8, isSigned: true).tileBytes == 1)
  #expect(IntegerColour(components: 2, bits: 8, isSigned: true).tileBytes == 2)
  #expect(rgba8ui.tileBytes == 4)
  #expect(IntegerColour(components: 4, bits: 16, isSigned: true).tileBytes == 8)
  #expect(rgba32i.tileBytes == 16)
  #expect(IntegerColour.packed1010102().tileBytes == 4 && IntegerColour.packed1010102().bytesPerPixel == 4)
}

@Test func anIntegerTargetsInternalAndWritebackFormatsAreTheRawOnesOfItsSize() {
  // 08 section 8.4.2: internal RAW8 32, RAW16 33, RAW32 34, RAW64 35, RAW128 36; writeback RAW8 0, RAW16 1, RAW32 3, RAW64 5, RAW128 7.
  #expect(r8ui.internalFormat == 32 && r8ui.writebackFormat == 0)
  #expect(rg16i.internalFormat == 34 && rg16i.writebackFormat == 3)
  #expect(IntegerColour(components: 1, bits: 16, isSigned: false).internalFormat == 33)
  #expect(IntegerColour(components: 1, bits: 16, isSigned: false).writebackFormat == 1)
  #expect(IntegerColour(components: 2, bits: 32, isSigned: false).internalFormat == 35)
  #expect(IntegerColour(components: 2, bits: 32, isSigned: false).writebackFormat == 5)
  #expect(rgba32i.internalFormat == 36 && rgba32i.writebackFormat == 7)
  #expect(IntegerColour.packed1010102().internalFormat == 34 && IntegerColour.packed1010102().writebackFormat == 3)
}

@Test func anIntegerTargetsMemoryFormatIsItsOwnTexelFormatWord() {
  // 05 section 5.2.2: index = group + 8 * (N - 1) + slot (UINT 128, SINT 192; slots 3, 4, 5); order RGBA for four components, RGB1 for fewer.
  #expect(r8ui.memoryFormatWord == 131 << 12 | 16)  // R8UI is 131
  #expect(IntegerColour(components: 1, bits: 8, isSigned: true).memoryFormatWord == 195 << 12 | 16)  // R8I is 195
  #expect(rg16i.memoryFormatWord == 204 << 12 | 16)  // RG16I is 204
  #expect(rgba8ui.memoryFormatWord == 155 << 12)  // RGBA8UI is 155
  #expect(rgba32i.memoryFormatWord == 221 << 12)  // RGBA32I is 221
  #expect(r32ui.memoryFormatWord == 133 << 12 | 16)  // R32UI is 133
  #expect(IntegerColour.packed1010102().memoryFormatWord == 71 << 12)  // RGB10 A2UI
}

@Test func anIntegerTargetsDescriptorIsRawWithTheIdentitySwizzle() throws {
  let target = RenderTargetDescriptor(
    format: .integer(rg16i), internalBufferOffset: 0, address: 0x1_0000, rowStride: 128, surfaceStride: 128 * 8, clearWord: 0)
  let w = try target.words()
  #expect(w[0] >> 26 == 34 && w[0] & 0xF == 0)
  #expect(w[1] >> 3 & 0x1F == 3 && w[1] >> 16 & 0xFFF == 0x688)
  // The raw conversion is not dithered, and its tile starts at zero (the clears of an integer attachment are draws).
  #expect(w[1] & 1 << 15 == 0)
  #expect(Array(w[12...15]) == [0, 0, 0, 0])
  // The 8-bit unorm target is as it was.
  let unorm = try RenderTargetDescriptor(format: .rgba8, address: 0x1_0000, rowStride: 256, surfaceStride: 256 * 8, clearWord: 0).words()
  #expect(unorm[0] >> 26 == 1 && unorm[1] >> 3 & 0x1F == 19 && unorm[1] & 1 << 15 != 0)
}

@Test func theTilePlanOfIntegerTargetsUsesTheirTileBytes() throws {
  // An RGBA32 target and an R8: 17 bytes a pixel.
  let plan = try #require(TilePlan.make(.g720, bytesPerSample: [rgba32i.tileBytes, r8ui.tileBytes], samples: 1))
  #expect(plan.offsets == [0, 16 * plan.tilePixels])
  #expect(plan.allocationBytes % 1024 == 0 && plan.allocationBytes >= 17 * plan.tilePixels)
}

@Test func anIntegerTargetsOpaqueDescriptorNamesItsFormatAndComponents() {
  var d = BlendDescriptor(renderTarget: 2, isSRGB: false, integer: rg16i)
  // Opaque, the format's real number of components minus one (09 section 9.10 step 6), the render target, its own pixel format.
  let words = d.words
  let word0: UInt32 = 1 << 9 | 1 << 11
  let replace = FixedFunctionBlend.replaceFunction
  let word1: UInt32 = 0xF << 28 | replace << 12 | replace
  let word2: UInt32 = 1 | 1 << 3 | 2 << 16
  let word3: UInt32 = 204 << 12 | 16
  #expect(words[0] == word0 && words[1] == word1 && words[2] == word2 && words[3] == word3)
  d = BlendDescriptor(renderTarget: 0, isSRGB: false, integer: rgba8ui)
  #expect(d.words[2] == 1 | 3 << 3 && d.words[3] == 155 << 12)
  // A blendable 8-bit target is as it was: four components, RGBA8 tile buffer.
  #expect(BlendDescriptor(renderTarget: 0).words[3] == 237 << 12 && BlendDescriptor(renderTarget: 0).words[2] == 1 | 3 << 3)
}

@Test func anIntegerTargetIsOpaqueOrAnEmptyShaderWhenNothingKeepsTheDestination() {
  let full = BlendState(enabled: false, writeMask: 0xF)
  let p = BlendDescriptor.integerPlanned(full, renderTarget: 1, format: r8ui)
  #expect(p.descriptor.mode == .opaque && p.shader == nil)
  let none = BlendState(enabled: false, writeMask: 0)
  let off = BlendDescriptor.integerPlanned(none, renderTarget: 1, format: r8ui)
  // Nothing written is a blend shader (its shader stores the destination again: a draw that stored nothing zeroed its pixels on the board).
  #expect(off.descriptor.mode == .shader && off.shader?.readsDestination == true && off.descriptor.blend.loadDestination)
  #expect(BlendDescriptor.integerTarget(none, renderTarget: 1, format: r8ui).mode == .off)
  // An equation is ignored: an integer attachment is never blended (alpha blending is no blend shader either).
  #expect(BlendDescriptor.integerPlanned(BlendState(enabled: true, equation: .alpha), renderTarget: 0, format: rgba8ui).shader == nil)
  // The channels the format lacks don't count: a red write of a one-channel format is the whole write, and green alone is none.
  #expect(BlendDescriptor.integerPlanned(BlendState(enabled: false, writeMask: 0x1), renderTarget: 0, format: r8ui).descriptor.mode == .opaque)
  #expect(BlendDescriptor.integerPlanned(BlendState(enabled: false, writeMask: 0x2), renderTarget: 0, format: r8ui).descriptor.mode == .shader)
  // Copy replaces, and a no-op operation writes nothing (09 section 9.7.1 row 1).
  #expect(BlendDescriptor.integerPlanned(BlendState(enabled: false, logicOp: .copy), renderTarget: 0, format: r8ui).shader == nil)
  #expect(BlendDescriptor.integerPlanned(BlendState(enabled: false, logicOp: .noop), renderTarget: 0, format: r8ui).descriptor.mode == .shader)
}

@Test func aPartialMaskOrALogicOperationOnAnIntegerTargetIsABlendShader() throws {
  let masked = BlendDescriptor.integerPlanned(BlendState(enabled: false, writeMask: 0x5), renderTarget: 3, format: rgba8ui)
  let spec = try #require(masked.shader)
  #expect(spec.integer == rgba8ui && spec.writeMask == 0x5 && spec.fullMask == 0xF && spec.logic == nil)
  #expect(spec.readsDestination)
  #expect(masked.descriptor.mode == .shader && masked.descriptor.blend.loadDestination)
  // A two-channel format's mask counts its own channels only.
  let two = BlendDescriptor.integerPlanned(BlendState(enabled: false, writeMask: 0xD), renderTarget: 0, format: rg16i)
  #expect(two.shader?.writeMask == 0x1)
  // A logic operation that doesn't read the destination loads nothing; one that does, loads it.
  let xor = BlendDescriptor.integerPlanned(BlendState(enabled: false, logicOp: .xor), renderTarget: 0, format: r32ui)
  #expect(xor.shader?.readsDestination == true && xor.descriptor.blend.loadDestination)
  let clear = BlendDescriptor.integerPlanned(BlendState(enabled: false, logicOp: .clear), renderTarget: 0, format: r32ui)
  #expect(clear.shader?.readsDestination == false && !clear.descriptor.blend.loadDestination)
}

@Test func anIntegerBlendShadersOperandIsTheOpaqueDescriptorOfItsFormat() {
  let spec = BlendShaderSpec(renderTarget: 2, writeMask: 0x3, logic: .and, integer: rg16i)
  // Opaque, the real component count minus one, the target, and the format's own pixel format (09 section 9.10 step 6).
  #expect(spec.opaqueOperand & 0xFFFF_FFFF == UInt64(1 | 1 << 3 | 2 << 16))
  #expect(spec.conversionWord == rg16i.memoryFormatWord && spec.opaqueOperand >> 32 == UInt64(rg16i.memoryFormatWord))
  #expect(spec.pixelIndexWord == 0xFF00_0000 | 2 << 8)
}
