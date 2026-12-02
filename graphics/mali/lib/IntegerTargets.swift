// SPDX-License-Identifier: BSD-3-Clause

// Pure integer colour targets (chinese-wall's valhall 05 section 5.3.6, 08 sections 8.4.2 and 8.8.3, 09 sections 9.6.2 and
// 9.7): a format that is not blendable in fixed function is held raw in the tile buffer, as it is in memory. Its internal
// format is `RAW8 + (ceil(log2(bits)) - 3)` (32 to 36), its writeback format the raw one of exactly its bits (0 to 7), its
// swizzle the identity, and the blend descriptor's memory format its own texel format word (05 section 5.3.1) with the
// register format automatic: the shader's integer lands in the format with the hardware's own saturation (the blend
// instruction's `auto32`, 09 section 9.8). Such a target is written in mode Opaque, or Off for an empty write mask; a blend, a
// partial write mask or a logic operation on it needs a blend shader (9.7.1 rows 2 and 5), which this driver doesn't make for
// the integer formats (`BlendRefusal.needsBlendShader`).
//
// The 32-bit float formats are held raw as well (05 section 5.3.6: not blendable, so raw): the same tile, writeback and swizzle,
// and the blend descriptor's memory format their own (R32F, RG32F or RGBA32F, 05 section 5.3.1). The shader's floats reach the
// format through the blend instruction's `f32` register format, which is the identity there, so a float target is written
// whole or masked, never blended (an equation is ignored, as an integer target's is), and a logic operation does not apply to it.

/// An integer colour format: one to four components of 8, 16 or 32 bits, or the packed 10:10:10:2 (red in the low bits); or a
/// 32-bit float one (`isFloat`), which is held raw alike.
public struct IntegerColour: Equatable, Sendable {
  public var components: Int
  /// The width of a component: 8, 16 or 32; 0 for the packed 10:10:10:2 format.
  public var bits: Int
  public var isSigned: Bool
  /// A 32-bit float format (`bits` is 32): the memory format is a float one, and the destination of a blend shader is read as floats.
  public var isFloat: Bool

  public init(components: Int, bits: Int, isSigned: Bool, isFloat: Bool = false) {
    self.components = components
    self.bits = bits
    self.isSigned = isSigned
    self.isFloat = isFloat
  }

  /// A 32-bit float format of one to four components.
  public static func float32(components: Int) -> IntegerColour {
    IntegerColour(components: components, bits: 32, isSigned: true, isFloat: true)
  }

  /// A2B10G10R10: ten bits of red in the low bits, then green, blue and two of alpha.
  public static func packed1010102(isSigned: Bool = false) -> IntegerColour {
    IntegerColour(components: 4, bits: 0, isSigned: isSigned)
  }

  public var isPacked: Bool { bits == 0 }

  /// The bytes of a pixel in memory.
  public var bytesPerPixel: Int { isPacked ? 4 : components * bits / 8 }

  /// The bytes one sample takes in the tile buffer: the memory size rounded up to a power of two (8.8.3).
  public var tileBytes: Int {
    var n = 1
    while n < bytesPerPixel { n *= 2 }
    return n
  }

  /// Internal Format (8.4.2): 32 for RAW8 up to 36 for RAW128, by the tile bytes.
  public var internalFormat: UInt32 {
    switch tileBytes {
    case 1: 32
    case 2: 33
    case 4: 34
    case 8: 35
    default: 36
    }
  }

  /// Writeback Format (8.4.2): the raw one of exactly the memory bytes.
  public var writebackFormat: UInt32 {
    switch bytesPerPixel {
    case 1: 0
    case 2: 1
    case 3: 2
    case 4: 3
    case 6: 4
    case 8: 5
    case 12: 6
    default: 7
    }
  }

  /// The blend descriptor's Memory Format, the 22-bit pixel format word of the format's own texel format (05 sections 5.2.1,
  /// 5.2.2 and 5.3.1): the index (`group + 8 * (N - 1) + slot`, UINT 128 and SINT 192, slots 3, 4 and 5 for 8, 16 and 32 bits;
  /// 71 and 73 for the packed one) at `[19:12]`, the order at `[7:0]` (RGBA for four components, RGB1 for fewer).
  public var memoryFormatWord: UInt32 {
    if isPacked { return (isSigned ? 73 : 71) << 12 }
    // R32F 167, RG32F 175, RGB32F 183 and RGBA32F 191 (05 section 5.2.1): 8 apart, as the integers' are.
    if isFloat { return (167 + 8 * UInt32(components - 1)) << 12 | (components == 4 ? 0 : 16) }
    let slot: UInt32 = bits == 8 ? 3 : (bits == 16 ? 4 : 5)
    let index = (isSigned ? 192 : 128) + 8 * UInt32(components - 1) + slot
    return index << 12 | (components == 4 ? 0 : 16)
  }

  /// The raw tile's four clear words for a clear of `value` (08 section 8.7.2: the memory format's packed value, repeated to fill the
  /// 16 bytes): the channels of a float format as their bits; zeros for an integer format, which is cleared by a draw.
  public func clearWords(_ value: [UInt32]) -> [UInt32] {
    guard isFloat else { return [0, 0, 0, 0] }
    switch components {
    case 1: return [value[0], value[0], value[0], value[0]]
    case 2: return [value[0], value[1], value[0], value[1]]
    default: return [value[0], value[1], value[2], value[3]]
    }
  }

  /// The components the conversion handles (Num Comps minus one, 09 section 9.10 step 6: the format's real count).
  public var componentsMinusOne: UInt32 { UInt32(components - 1) }
}
