// SPDX-License-Identifier: BSD-3-Clause

// RSA signature verification (RFC 8017: RSASSA-PKCS1-v1_5 §8.2 and
// RSASSA-PSS §8.1), for the TLS 1.3 client's certificate chains and
// CertificateVerify (D190). Ours, tier 0.
//
// Only public values are handled (a modulus, an exponent, a signature and
// a digest), so nothing here is constant time but the comparisons of an
// encoded message, which are by `constantTimeEqual`. The power is
// Montgomery's: a modulus of up to 4096 bits as 64-bit limbs, R^2 made by
// doubling, the exponent (an odd number from 3 to 2^32 - 1) taken from the
// top bit. A PKCS#1 signature is accepted only if the whole encoded
// message it recovers equals the one made from the digest, so no padding
// is parsed.

public enum RSAHash: Sendable {
  case sha256, sha384, sha512

  public var digestLength: Int {
    switch self {
    case .sha256: 32
    case .sha384: 48
    case .sha512: 64
    }
  }

  public func hash(_ bytes: [UInt8]) -> [UInt8] {
    switch self {
    case .sha256: SHA256.hash(bytes)
    case .sha384: SHA384.hash(bytes)
    case .sha512: SHA512.hash(bytes)
    }
  }

  /// RFC 8017 §9.2 note 1's DigestInfo header.
  var digestInfo: [UInt8] {
    switch self {
    case .sha256: [0x30, 0x31, 0x30, 0x0D, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20]
    case .sha384: [0x30, 0x41, 0x30, 0x0D, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02, 0x05, 0x00, 0x04, 0x30]
    case .sha512: [0x30, 0x51, 0x30, 0x0D, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03, 0x05, 0x00, 0x04, 0x40]
    }
  }
}

public struct RSAPublicKey: Sendable {
  let n: [UInt64]
  let exponent: UInt64
  let k0: UInt64
  /// R^2 mod n.
  let rr: [UInt64]
  /// The modulus's size in bytes and in bits.
  let byteCount: Int
  let bitCount: Int

  /// A key from big-endian values: a modulus of 1024 to 4096 bits, odd; an odd exponent from 3 to 2^32 - 1.
  public init?(modulus: [UInt8], exponent e: [UInt8]) {
    var m = modulus[...], x = e[...]
    while m.first == 0 { m = m.dropFirst() }
    while x.first == 0 { x = x.dropFirst() }
    guard let top = m.first, m.count >= 128, m.count <= 512, 8 * (m.count - 1) + (8 - top.leadingZeroBitCount) >= 1024, m.last.map({ $0 & 1 == 1 }) == true, x.count >= 1,
      x.count <= 4
    else { return nil }
    var ev: UInt64 = 0
    for b in x { ev = ev << 8 | UInt64(b) }
    guard ev >= 3, ev & 1 == 1 else { return nil }
    byteCount = m.count
    bitCount = 8 * (m.count - 1) + (8 - top.leadingZeroBitCount)
    n = RSAPublicKey.limbs(Array(m), count: (m.count + 7) / 8)
    exponent = ev
    var inverse: UInt64 = 1
    for _ in 0..<6 { inverse = inverse &* (2 &- n[0] &* inverse) }
    k0 = 0 &- inverse
    // 2^(2 * 64 * L) mod n, by doubling 1.
    var r = [UInt64](repeating: 0, count: n.count)
    r[0] = 1
    for _ in 0..<(128 * n.count) { r = RSAPublicKey.double(r, n) }
    rr = r
  }

  static func limbs(_ b: [UInt8], count: Int) -> [UInt64] {
    var r = [UInt64](repeating: 0, count: count)
    for i in 0..<b.count { r[(b.count - 1 - i) >> 3] |= UInt64(b[i]) << UInt64(8 * ((b.count - 1 - i) & 7)) }
    return r
  }

  /// a >= b, for equal lengths.
  static func atLeast(_ a: [UInt64], _ b: [UInt64]) -> Bool {
    var i = a.count - 1
    while i >= 0 {
      if a[i] != b[i] { return a[i] > b[i] }
      i -= 1
    }
    return true
  }

  static func subtract(_ a: inout [UInt64], _ b: [UInt64]) {
    var borrow: UInt64 = 0
    for i in 0..<a.count { (a[i], borrow) = subBorrow(a[i], b[i], borrow) }
  }

  /// 2a mod n, for a < n.
  static func double(_ a: [UInt64], _ n: [UInt64]) -> [UInt64] {
    var r = a
    var carry: UInt64 = 0
    for i in 0..<r.count { (r[i], carry) = addCarry(a[i], a[i], carry) }
    if carry == 1 || atLeast(r, n) { subtract(&r, n) }
    return r
  }

  /// a * b / R mod n (CIOS).
  func mul(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
    let s = n.count
    var t = [UInt64](repeating: 0, count: s + 2)
    for i in 0..<s {
      var c: UInt64 = 0
      for j in 0..<s { (t[j], c) = multiplyAdd(a[j], b[i], t[j], c) }
      (t[s], t[s + 1]) = addCarry(t[s], c, 0)
      let q = t[0] &* k0
      (_, c) = multiplyAdd(q, n[0], t[0], 0)
      for j in 1..<s { (t[j - 1], c) = multiplyAdd(q, n[j], t[j], c) }
      let (v, c2) = addCarry(t[s], c, 0)
      t[s - 1] = v
      t[s] = t[s + 1] &+ c2
    }
    var r = Array(t[0..<s])
    if t[s] == 1 || RSAPublicKey.atLeast(r, n) { RSAPublicKey.subtract(&r, n) }
    return r
  }

  /// signature^e mod n as byteCount bytes, nil if the signature is not below n or its length is not the modulus's.
  func recover(_ signature: [UInt8]) -> [UInt8]? {
    guard signature.count == byteCount else { return nil }
    let s = RSAPublicKey.limbs(signature, count: n.count)
    guard !RSAPublicKey.atLeast(s, n) else { return nil }
    let base = mul(s, rr)
    var r = base
    var bit = 62
    while (exponent >> UInt64(bit)) & 1 == 0 { bit -= 1 }
    bit -= 1  // r = base already holds the top bit
    while bit >= 0 {
      r = mul(r, r)
      if (exponent >> UInt64(bit)) & 1 == 1 { r = mul(r, base) }
      bit -= 1
    }
    var one = [UInt64](repeating: 0, count: n.count)
    one[0] = 1
    r = mul(r, one)
    var out = [UInt8](repeating: 0, count: byteCount)
    for i in 0..<byteCount { out[byteCount - 1 - i] = UInt8(truncatingIfNeeded: r[i >> 3] >> UInt64(8 * (i & 7))) }
    return out
  }

  /// RSASSA-PKCS1-v1_5: the signature of `digest` (made with `hash`).
  public func verifyPKCS1v15(digest: [UInt8], hash: RSAHash, signature: [UInt8]) -> Bool {
    guard digest.count == hash.digestLength, let em = recover(signature) else { return false }
    let info = hash.digestInfo
    let padding = byteCount - info.count - digest.count - 3
    guard padding >= 8 else { return false }
    let expected = [0, 1] + [UInt8](repeating: 0xFF, count: padding) + [0] + info + digest
    return constantTimeEqual(em, expected)
  }

  /// RSASSA-PSS with MGF1 of the same hash. `saltLength` is the digest's length when nil.
  public func verifyPSS(digest: [UInt8], hash: RSAHash, signature: [UInt8], saltLength: Int? = nil) -> Bool {
    let h = hash.digestLength, sLen = saltLength ?? h
    guard digest.count == h, sLen >= 0, var em = recover(signature) else { return false }
    let emBits = bitCount - 1
    let emLen = (emBits + 7) / 8
    if emLen == byteCount - 1 {
      guard em[0] == 0 else { return false }
      em.removeFirst()
    }
    guard emLen >= h + sLen + 2, em[emLen - 1] == 0xBC else { return false }
    let dbLen = emLen - h - 1
    let unused = UInt8(truncatingIfNeeded: 8 * emLen - emBits)
    guard em[0] >> (8 - unused) == 0 || unused == 0 else { return false }
    let seed = Array(em[dbLen..<(emLen - 1)])
    var db = Array(em[0..<dbLen])
    var counter: UInt32 = 0, at = 0
    while at < dbLen {
      let block = hash.hash(seed + [UInt8(truncatingIfNeeded: counter >> 24), UInt8(truncatingIfNeeded: counter >> 16),
                                   UInt8(truncatingIfNeeded: counter >> 8), UInt8(truncatingIfNeeded: counter)])
      for b in block where at < dbLen {
        db[at] ^= b
        at += 1
      }
      counter += 1
    }
    if unused > 0 { db[0] &= 0xFF >> unused }
    let zeros = dbLen - sLen - 1
    guard zeros >= 0 else { return false }
    for i in 0..<zeros where db[i] != 0 { return false }
    guard db[zeros] == 1 else { return false }
    let salt = Array(db[(zeros + 1)...])
    let check = hash.hash([UInt8](repeating: 0, count: 8) + digest + salt)
    return constantTimeEqual(check, seed)
  }
}
