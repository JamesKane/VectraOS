// SPDX-License-Identifier: BSD-3-Clause

// The two C symbols Embedded Swift's hashed collections reach for: `ceil` (a table's scale) and `arc4random_buf` (the hash seed).
// The seed is the counter, mixed: it only keeps tables from being predictable by position, it is not a source of secrets. The libc
// takes these over when it is built over Athanor.

@c public func ceil(_ x: Double) -> Double {
    let bits = x.bitPattern
    let exponent = Int((bits >> 52) & 0x7ff) - 1023
    if exponent >= 52 { return x }                                               // an integer already (or infinite, or NaN)
    if exponent < 0 {
        if bits << 1 == 0 { return x }                                           // a zero
        return bits >> 63 == 0 ? 1.0 : Double(bitPattern: 1 << 63)             // (0, 1] -> 1; [-1, 0) -> -0
    }
    let fraction: UInt64 = (1 << 52) - 1
    let mask = fraction >> UInt64(exponent)
    if bits & mask == 0 { return x }
    let truncated = bits & ~mask
    if bits >> 63 != 0 { return Double(bitPattern: truncated) }                  // negative: toward zero is up
    return Double(bitPattern: truncated) + 1.0
}

nonisolated(unsafe) var hashSeed: UInt64 = 0x9e37_79b9_7f4a_7c15

@c public func arc4random_buf(_ buffer: UnsafeMutableRawPointer?, _ length: Int) {
    guard let buffer = unsafe buffer else { return }
    var i = 0
    while i < length {
        hashSeed = hashSeed &+ ath_counter() &+ 0x9e37_79b9_7f4a_7c15
        var z = hashSeed
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        z ^= z >> 31
        var b = 0
        while b < 8, i < length { unsafe buffer.storeBytes(of: UInt8(truncatingIfNeeded: z >> UInt64(b * 8)), toByteOffset: i, as: UInt8.self); i += 1; b += 1 }
    }
}

/// `floorf` by the bits, as `ceil` is: what the UI's layout and rasterising reach for.
@c public func floorf(_ x: Float) -> Float {
    let bits = x.bitPattern
    let exponent = Int((bits >> 23) & 0xff) - 127
    if exponent >= 23 { return x }                                               // an integer already (or infinite, or NaN)
    if exponent < 0 {
        if bits << 1 == 0 { return x }
        return bits >> 31 == 0 ? 0.0 : -1.0                                      // [0, 1) -> 0; (-1, 0) -> -1
    }
    let fraction: UInt32 = (1 << 23) - 1
    let mask = fraction >> UInt32(exponent)
    if bits & mask == 0 { return x }
    let truncated = bits & ~mask
    if bits >> 31 != 0 { return Float(bitPattern: truncated) - 1.0 }            // negative: toward zero is up, so one down
    return Float(bitPattern: truncated)
}
