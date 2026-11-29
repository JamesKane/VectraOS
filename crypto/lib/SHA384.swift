// SPDX-License-Identifier: BSD-3-Clause

// SHA-384 (FIPS 180-4 §6.5): ours, tier 0. SHA-512 with another initial
// hash value (the first 64 bits of the fractional parts of the square
// roots of the ninth to sixteenth primes) and the digest cut to its first
// 48 bytes, so it is `SHA512`'s compression and padding, unchanged. The
// TLS 1.3 client verifies certificates signed with it (D190). Its time
// depends only on the message's length.

public struct SHA384 {
  /// §5.3.4's initial hash value.
  static let initial: InlineArray<8, UInt64> = [
    0xCBBB_9D5D_C105_9ED8, 0x629A_292A_367C_D507, 0x9159_015A_3070_DD17, 0x152F_ECD8_F70E_5939,
    0x6733_2667_FFC0_0B31, 0x8EB4_4A87_6858_1511, 0xDB0C_2E0D_64F9_8FA7, 0x47B5_481D_BEFA_4FA4,
  ]

  /// The digest's size, and a block's.
  public static let digestSize = 48
  public static let blockSize = 128

  var inner = SHA512(state: SHA384.initial)

  public init() {}

  /// Adds `input` to the message.
  public mutating func update(_ input: borrowing Span<UInt8>) { inner.update(input) }

  public mutating func update(_ input: [UInt8]) { inner.update(input) }

  /// The 48-byte digest of the message so far.
  public func finalize() -> [UInt8] { Array(inner.finalize()[0..<48]) }

  /// SHA-384 of `bytes`.
  public static func hash(_ bytes: [UInt8]) -> [UInt8] {
    var h = SHA384()
    h.update(bytes)
    return h.finalize()
  }
}
