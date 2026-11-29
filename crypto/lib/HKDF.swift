// SPDX-License-Identifier: BSD-3-Clause

// HKDF with HMAC-SHA-256 (RFC 5869): ours, tier 0. The TLS 1.3 client's key
// schedule is built on it (RFC 8446 §7.1, D190). Noise's two-output HKDF
// (services/9gate/noise) is its own, as Noise defines it.

public enum HKDFSHA256 {
  /// §2.2: the pseudorandom key of `ikm`; an empty salt is 32 zero bytes.
  public static func extract(salt: [UInt8], ikm: [UInt8]) -> [UInt8] {
    HMACSHA256.authenticate(ikm, key: salt.isEmpty ? [UInt8](repeating: 0, count: 32) : salt)
  }

  /// §2.3: `length` bytes (at most 255 * 32) from `prk` and `info`.
  public static func expand(prk: [UInt8], info: [UInt8], length: Int) -> [UInt8] {
    precondition(length >= 0 && length <= 255 * 32, "HKDF gives at most 255 blocks")
    var out: [UInt8] = []
    out.reserveCapacity(length)
    var t: [UInt8] = []
    var counter: UInt8 = 1
    while out.count < length {
      var h = HMACSHA256(key: prk)
      h.update(t)
      h.update(info)
      h.update([counter])
      t = h.finalize()
      out += t
      counter &+= 1
    }
    return Array(out[0..<length])
  }

  /// Extract then expand.
  public static func derive(salt: [UInt8], ikm: [UInt8], info: [UInt8], length: Int) -> [UInt8] {
    expand(prk: extract(salt: salt, ikm: ikm), info: info, length: length)
  }
}
