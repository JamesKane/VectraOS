// SPDX-License-Identifier: BSD-3-Clause

// The 16-bit packed colour targets against valhall 05 sections 5.2.2.1 and 5.3.6, 08 sections 8.4.2, 8.4.5 and 8.7.2 (internal and
// writeback formats, the writeback swizzle, the clear word) and 09 section 9.6.2 (the blend descriptor's memory format).

import MaliCore
import Testing

private let rgb565 = PackedColour(shape: .rgb565, stored: [0, 1, 2])
private let bgr565 = PackedColour(shape: .rgb565, stored: [2, 1, 0])
private let a4b4g4r4 = PackedColour(shape: .rgba4444, stored: [0, 1, 2, 3])
private let b4g4r4a4 = PackedColour(shape: .rgba4444, stored: [3, 0, 1, 2])
private let r4g4b4a4 = PackedColour(shape: .rgba4444, stored: [3, 2, 1, 0])
private let a1b5g5r5 = PackedColour(shape: .rgba5551, stored: [0, 1, 2, 3])

@Test func aPackedTargetsInternalAndWritebackFormatsAreTheTableOf8_4_2() {
  #expect(rgb565.internalFormat == 5 && rgb565.writebackFormat == 21)
  #expect(a4b4g4r4.internalFormat == 4 && a4b4g4r4.writebackFormat == 20)
  #expect(a1b5g5r5.internalFormat == 6 && a1b5g5r5.writebackFormat == 28)
  // A blendable format is four bytes in the tile buffer, two in memory.
  #expect(rgb565.tileBytes == 4 && rgb565.memoryBytes == 2)
  #expect(ColourFormat.packed(rgb565).tileBytes == 4 && ColourFormat.packed(rgb565).memoryBytes == 2)
  #expect(ColourFormat.packed(a4b4g4r4).internalFormatValue == 4 && ColourFormat.packed(a4b4g4r4).writebackFormatValue == 20)
}

@Test func aPackedTargetsMemoryFormatIsTheTileBuffersOwnNotDitheredInOrderRGBA() {
  // 09 section 9.6.2: 227, 233 and 225, order RGBA (0): the fixed-function blender doesn't accept RGB1.
  #expect(rgb565.memoryFormatWord == 227 << 12)
  #expect(a4b4g4r4.memoryFormatWord == 233 << 12)
  #expect(a1b5g5r5.memoryFormatWord == 225 << 12)
}

@Test func aPackedTargetsSwizzleSaysWhichChannelEachStoredFieldTakes() {
  // 05 section 5.2.4: output channel R is bits 2:0 ... A bits 11:9; 0 R, 1 G, 2 B, 3 A. Red in the low bits is the identity.
  #expect(rgb565.swizzle == 0x688)
  #expect(a4b4g4r4.swizzle == 0x688)
  #expect(a1b5g5r5.swizzle == 0x688)
  // Blue in the low bits (565, 4444's BGRA, 5551's): red and blue exchanged, like BGRA 8-bit.
  #expect(bgr565.swizzle == 0x60A)
  // Alpha in the low bits: the fields hold A, R, G, B (B4G4R4A4) or A, B, G, R (R4G4B4A4).
  #expect(b4g4r4a4.swizzle == 3 | 0 << 3 | 1 << 6 | 2 << 9)
  #expect(r4g4b4a4.swizzle == 3 | 2 << 3 | 1 << 6 | 0 << 9)
  #expect(ColourFormat.packed(bgr565).swizzle == bgr565.swizzle)
}

@Test func aPackedClearWordPutsTheIntegerBitsOverTheFractionBitsRedFirst() {
  // 08 section 8.7.2's worked example 2: (1.0, 0.5, 0.0) in R5G6B5A0 is 0x000803E0.
  #expect(rgb565.clearWord(red: 1, green: 0.5, blue: 0, alpha: 0.3) == 0x0008_03E0)
  // R4G4B4A4: four integer and four fraction bits each, so a channel is v << 4 in its byte.
  #expect(a4b4g4r4.clearWord(red: 1, green: 0, blue: 1, alpha: 0) == 0x00F0_00F0)
  #expect(a4b4g4r4.clearWord(red: 0, green: 1, blue: 0, alpha: 1) == 0xF000_F000 | 0)
  #expect(a4b4g4r4.clearWord(red: 0.5, green: 0.5, blue: 0.5, alpha: 0.5) == 0x8080_8080)  // 7.5 rounds to 8 (to even)
  // R5G5B5A1: five and five bits, then alpha's one and one at bit 30.
  #expect(a1b5g5r5.clearWord(red: 1, green: 0, blue: 0, alpha: 1) == 0x8000_03E0)
  #expect(a1b5g5r5.clearWord(red: 0, green: 1, blue: 1, alpha: 0) == 0x3E0F_8000)
  // Clamped to [0, 1].
  #expect(rgb565.clearWord(red: 7, green: -1, blue: 0, alpha: 0) == 0x0000_03E0)
  #expect(ColourFormat.packed(rgb565).clearWords(red: 1, green: 0.5, blue: 0, alpha: 1) == [0x0008_03E0, 0x0008_03E0, 0x0008_03E0, 0x0008_03E0])
}

@Test func aPackedTargetDescriptorIsWrittenBackThroughItsFormatsAndNotDithered() throws {
  let d = RenderTargetDescriptor(format: .packed(b4g4r4a4), address: 0x1000, rowStride: 64, surfaceStride: 64 * 8, clearWord: 0)
  let w = try d.words()
  #expect(w[0] >> 26 == 4)
  #expect((w[1] >> 3) & 31 == 20)
  #expect((w[1] >> 16) & 0xFFF == b4g4r4a4.swizzle)
  #expect((w[1] >> 15) & 1 == 0, "dithering would add noise to the exact value")
}

@Test func aPackedTargetsBlendDescriptorConvertsThroughItsOwnMemoryFormat() {
  let d = BlendDescriptor(renderTarget: 0, isSRGB: false, packed: rgb565)
  #expect(d.words[3] == 227 << 12)
  // Four components, as the fixed-function conversion needs whatever the format's own count (09 section 9.6.1).
  #expect((d.words[2] >> 3) & 3 == 3)
  let spec = BlendShaderSpec(renderTarget: 1, writeMask: 0x7, packed: a4b4g4r4)
  #expect(spec.conversionWord == 233 << 12 && spec.opaqueOperand >> 32 == 233 << 12)
  #expect(BlendDescriptor(shader: spec).packed == a4b4g4r4)
}

@Test func aPackedTargetsBlendIsPlannedLikeAnEightBitOnes() {
  let state = BlendState(enabled: true, equation: .alpha, writeMask: 0xF)
  let plan = BlendDescriptor.planned(state, renderTarget: 0, isSRGB: false, packed: a4b4g4r4)
  #expect(plan.shader == nil && plan.descriptor.mode == .fixedFunction && plan.descriptor.packed == a4b4g4r4)
  #expect(plan.descriptor.words[3] == 233 << 12)
  // A logic operation is a blend shader of the target's own format.
  var logic = state
  logic.logicOp = .xor
  let shader = BlendDescriptor.planned(logic, renderTarget: 0, isSRGB: false, packed: rgb565)
  #expect(shader.shader?.packed == rgb565 && shader.descriptor.mode == .shader)
}
