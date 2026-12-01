// SPDX-License-Identifier: BSD-3-Clause

// The 16-bit packed colour targets (chinese-wall's valhall 05 sections 5.2.2.1, 5.3.1 and 5.3.6, 08 sections 8.4.2, 8.4.5 and 8.7.2,
// 09 section 9.6.2): a blendable format of 565, 4444 or 5551 bits is held in the tile buffer as four bytes (internal formats 5, 4 and 6),
// always in the order red, green, blue, alpha from the low bits, and written back to the memory format by the target's channel
// swizzle: the channel each stored field, from the least significant, takes from the tile. The blend descriptor's memory format
// is the tile buffer's own (formats 227, 233 and 225, order RGBA: the fixed-function blender doesn't accept RGB1), and the
// clear value is packed with the dither fraction bits zero.

/// A 16-bit packed colour format of a render target.
public struct PackedColour: Equatable, Sendable {
  /// The widths of the fields.
  public enum Shape: Equatable, Sendable {
    /// Five bits of red, six of green and five of blue; alpha reads one and is not stored.
    case rgb565
    /// Four bits of each of the four channels.
    case rgba4444
    /// Five bits of each colour channel and one of alpha.
    case rgba5551
  }

  public var shape: Shape
  /// The channel (0 red, 1 green, 2 blue, 3 alpha) each stored field holds, from the least significant: Vulkan's A4B4G4R4 holds
  /// red, green, blue, alpha, and its B4G4R4A4 alpha, red, green, blue.
  public var stored: [UInt32]

  public init(shape: Shape, stored: [UInt32]) {
    self.shape = shape
    self.stored = stored
  }

  /// The bytes of a pixel in memory, and the bytes one sample takes in the tile buffer (08 section 8.4.2: a blendable format is
  /// always four).
  public var memoryBytes: Int { 2 }
  public var tileBytes: Int { 4 }

  /// Internal Format (8.4.2): R5G6B5A0 5, R4G4B4A4 4, R5G5B5A1 6.
  public var internalFormat: UInt32 {
    switch shape {
    case .rgb565: 5
    case .rgba4444: 4
    case .rgba5551: 6
    }
  }

  /// Writeback Format (8.4.2): R5G6B5 21, R4G4B4A4 20, R5G5B5A1 28.
  public var writebackFormat: UInt32 {
    switch shape {
    case .rgb565: 21
    case .rgba4444: 20
    case .rgba5551: 28
    }
  }

  /// The target's 12-bit channel swizzle (8.4.5, 5.2.4): the writeback's field `i` takes the channel stored there. A format without
  /// alpha stores no fourth field, which takes alpha (the writeback format has no field for it).
  public var swizzle: UInt32 {
    var w: UInt32 = 0
    for i in 0..<4 {
      let c: UInt32 = i < stored.count ? stored[i] : UInt32(i)
      w |= c << UInt32(3 * i)
    }
    return w
  }

  /// The blend descriptor's Memory Format (9.6.2): the tile buffer's pixel format, not dithered, in order RGBA.
  public var memoryFormatWord: UInt32 {
    switch shape {
    case .rgb565: 227 << 12
    case .rgba4444: 233 << 12
    case .rgba5551: 225 << 12
    }
  }

  /// The width of each channel's integer bits and its fraction bits in the clear word (8.7.2): red, green, blue, alpha.
  private var integerBits: [UInt32] {
    switch shape {
    case .rgb565: [5, 6, 5, 0]
    case .rgba4444: [4, 4, 4, 4]
    case .rgba5551: [5, 5, 5, 1]
    }
  }

  private var fractionBits: [UInt32] {
    switch shape {
    case .rgb565: [5, 4, 5, 2]
    case .rgba4444: [4, 4, 4, 4]
    case .rgba5551: [5, 5, 5, 1]
    }
  }

  /// The clear word (8.7.2): each channel clamped to [0, 1], rounded to nearest even at its integer bits, shifted over its fraction
  /// bits (zero, undithered), red in the low bits. The memory order is not in it (the swizzle does that on writeback).
  public func clearWord(red: Float, green: Float, blue: Float, alpha: Float) -> UInt32 {
    var word: UInt32 = 0
    var at: UInt32 = 0
    let values = [red, green, blue, alpha]
    let bits = integerBits, fraction = fractionBits
    for i in 0..<4 {
      let top = Float((UInt32(1) << bits[i]) - 1)
      let v = PackedColour.roundEven(min(max(values[i], 0), 1) * top)
      word |= (v << fraction[i]) << at
      at += bits[i] + fraction[i]
    }
    return word
  }

  /// Round to nearest, ties to even, of a value in [0, 255] (no libm in tier 0 code).
  static func roundEven(_ x: Float) -> UInt32 {
    var n = UInt32(x)
    let fraction = x - Float(n)
    if fraction > 0.5 || (fraction == 0.5 && n & 1 == 1) { n += 1 }
    return n
  }
}
