// SPDX-License-Identifier: BSD-3-Clause

// Arithmetic modulo a 256-bit odd modulus in Montgomery form (R = 2^256),
// for P-256's field (p) and its group order (n). Ours, tier 0.
//
// An element is four 64-bit limbs, little-endian, always below the
// modulus. A product is the CIOS method: 64-bit products come from
// `multipliedFullWidth` (the machine's multiply, no library call), the
// final subtraction of the modulus is by a mask. Carries and borrows are
// computed with bit arithmetic, never a comparison or a branch, so every
// operation does the same work whatever the values: nothing depends on a
// secret. Only `pow`, whose exponent is a public constant (an inverse),
// branches on its exponent's bits.

typealias U256 = InlineArray<4, UInt64>

@inline(__always) func addCarry(_ a: UInt64, _ b: UInt64, _ c: UInt64) -> (UInt64, UInt64) {
  let s1 = a &+ b
  let c1 = ((a & b) | ((a | b) & ~s1)) >> 63
  let s2 = s1 &+ c
  let c2 = ((s1 & c) | ((s1 | c) & ~s2)) >> 63
  return (s2, c1 | c2)
}

@inline(__always) func subBorrow(_ a: UInt64, _ b: UInt64, _ c: UInt64) -> (UInt64, UInt64) {
  let d1 = a &- b
  let b1 = ((~a & b) | (~(a ^ b) & d1)) >> 63
  let d2 = d1 &- c
  let b2 = ((~d1 & c) | (~(d1 ^ c) & d2)) >> 63
  return (d2, b1 | b2)
}

/// a * b + c + d as (low, high); it cannot overflow 128 bits.
@inline(__always) func multiplyAdd(_ a: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64) -> (UInt64, UInt64) {
  let (hi, lo) = a.multipliedFullWidth(by: b)
  let (l1, c1) = addCarry(lo, c, 0)
  let (l2, c2) = addCarry(l1, d, 0)
  return (l2, hi &+ c1 &+ c2)
}

/// All ones when a == b, else zero.
@inline(__always) func equalMask(_ a: UInt64, _ b: UInt64) -> UInt64 {
  let x = a ^ b
  return ((x | (0 &- x)) >> 63) &- 1
}

struct Mont256 {
  let m: U256
  /// -m^-1 mod 2^64.
  let k0: UInt64
  /// R mod m: the Montgomery form of 1.
  let one: U256
  /// R^2 mod m: multiplying by it converts to Montgomery form.
  let rr: U256

  init(_ m0: UInt64, _ m1: UInt64, _ m2: UInt64, _ m3: UInt64) {
    let modulus: U256 = [m0, m1, m2, m3]
    var inverse: UInt64 = 1
    for _ in 0..<6 { inverse = inverse &* (2 &- m0 &* inverse) }
    var r: U256 = [1, 0, 0, 0]
    for _ in 0..<256 { r = Mont256.add(r, r, modulus) }
    let r1 = r
    for _ in 0..<256 { r = Mont256.add(r, r, modulus) }
    m = modulus
    k0 = 0 &- inverse
    one = r1
    rr = r
  }

  /// t, with a carry `top` above it, minus m when that is at least m.
  static func reduce(_ t: U256, top: UInt64, _ m: U256) -> U256 {
    var d: U256 = [0, 0, 0, 0]
    var borrow: UInt64 = 0
    for i in 0..<4 { (d[i], borrow) = subBorrow(t[i], m[i], borrow) }
    let mask = 0 &- (top | (borrow ^ 1))
    var r: U256 = [0, 0, 0, 0]
    for i in 0..<4 { r[i] = (d[i] & mask) | (t[i] & ~mask) }
    return r
  }

  static func add(_ a: U256, _ b: U256, _ m: U256) -> U256 {
    var s: U256 = [0, 0, 0, 0]
    var carry: UInt64 = 0
    for i in 0..<4 { (s[i], carry) = addCarry(a[i], b[i], carry) }
    return reduce(s, top: carry, m)
  }

  func add(_ a: U256, _ b: U256) -> U256 { Mont256.add(a, b, m) }

  func sub(_ a: U256, _ b: U256) -> U256 {
    var d: U256 = [0, 0, 0, 0]
    var borrow: UInt64 = 0
    for i in 0..<4 { (d[i], borrow) = subBorrow(a[i], b[i], borrow) }
    let mask = 0 &- borrow
    var carry: UInt64 = 0
    var r: U256 = [0, 0, 0, 0]
    for i in 0..<4 { (r[i], carry) = addCarry(d[i], m[i] & mask, carry) }
    return r
  }

  /// a * b / R mod m.
  func mul(_ a: U256, _ b: U256) -> U256 {
    var t: InlineArray<6, UInt64> = [0, 0, 0, 0, 0, 0]
    for i in 0..<4 {
      var c: UInt64 = 0
      for j in 0..<4 { (t[j], c) = multiplyAdd(a[j], b[i], t[j], c) }
      (t[4], t[5]) = addCarry(t[4], c, 0)
      let q = t[0] &* k0
      (_, c) = multiplyAdd(q, m[0], t[0], 0)
      for j in 1..<4 { (t[j - 1], c) = multiplyAdd(q, m[j], t[j], c) }
      let (s, c2) = addCarry(t[4], c, 0)
      t[3] = s
      t[4] = t[5] &+ c2
    }
    return Mont256.reduce([t[0], t[1], t[2], t[3]], top: t[4], m)
  }

  func square(_ a: U256) -> U256 { mul(a, a) }

  func toMont(_ a: U256) -> U256 { mul(a, rr) }
  func fromMont(_ a: U256) -> U256 { mul(a, [1, 0, 0, 0]) }

  /// a^e for a public exponent e (little-endian limbs), Montgomery in and out.
  func pow(_ a: U256, _ e: U256) -> U256 {
    var r = one
    for i in stride(from: 255, through: 0, by: -1) {
      r = square(r)
      if (e[i >> 6] >> UInt64(i & 63)) & 1 == 1 { r = mul(r, a) }
    }
    return r
  }

  /// 1 when a is zero.
  static func isZero(_ a: U256) -> UInt64 {
    let x = a[0] | a[1] | a[2] | a[3]
    return 1 ^ ((x | (0 &- x)) >> 63)
  }

  /// 1 when a < b (as integers).
  static func less(_ a: U256, _ b: U256) -> UInt64 {
    var borrow: UInt64 = 0
    for i in 0..<4 { (_, borrow) = subBorrow(a[i], b[i], borrow) }
    return borrow
  }

  /// 32 big-endian bytes (as many as there are, at most 32, zero padded on the left).
  static func load(_ b: [UInt8]) -> U256 {
    var r: U256 = [0, 0, 0, 0]
    let n = b.count
    for i in 0..<n where n - 1 - i < 32 { r[(n - 1 - i) >> 3] |= UInt64(b[i]) << UInt64(8 * ((n - 1 - i) & 7)) }
    return r
  }

  static func store(_ a: U256) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: 32)
    for i in 0..<32 { out[31 - i] = UInt8(truncatingIfNeeded: a[i >> 3] >> UInt64(8 * (i & 7))) }
    return out
  }
}

extension Mont256 {
  /// P-256's field: p = 2^256 - 2^224 + 2^192 + 2^96 - 1.
  static let p = Mont256(0xFFFF_FFFF_FFFF_FFFF, 0x0000_0000_FFFF_FFFF, 0, 0xFFFF_FFFF_0000_0001)
  /// P-256's group order n.
  static let n = Mont256(0xF3B9_CAC2_FC63_2551, 0xBCE6_FAAD_A717_9E84, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_0000_0000)
}
