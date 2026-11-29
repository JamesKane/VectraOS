// SPDX-License-Identifier: BSD-3-Clause

// AES-128-GCM and AES-256-GCM (NIST SP 800-38D): ours, tier 0. The TLS 1.3
// client's record cipher (D190), with a 96-bit nonce only: the one length
// TLS uses, which makes the counter block the nonce and 1.
//
// Constant time, as AES.swift is: the cipher is its bitsliced core (no
// table is indexed by the key or the data), four counter blocks at once.
// GHASH multiplies in GF(2^128) one bit of the data at a time with
// masks: each of 128 steps adds the key's multiple by an all-ones or
// all-zeros mask taken from a bit of the data and doubles it with the
// field's polynomial the same way, so no branch or address depends on a
// secret. (A table of the key's multiples, as libsec's, is indexed by
// the data and leaks through the cache.) It is slow, about 128 steps
// a block, and the records of an edge client are small.
//
// Blocks are two big-endian 64-bit halves, GCM's bit order: bit 0 of the
// field element is the most significant bit of the first byte.

public struct AESGCM: Sendable {
  /// A 128-bit field element: `high` holds bytes 0..<8.
  struct Block: Sendable {
    var high: UInt64
    var low: UInt64
  }

  let words: [UInt32]
  /// The hash key, E_K(0^128).
  let h: Block

  /// The schedule of a 16- or 32-byte key.
  public init(key: [UInt8]) {
    precondition(key.count == 16 || key.count == 32, "an AES-GCM key is 16 or 32 bytes")
    words = AESCore.expand(key)
    let zero = AESGCM.encryptBlocks(words, [UInt8](repeating: 0, count: 16))
    h = AESGCM.load(zero, 0)
  }

  static func load(_ b: [UInt8], _ at: Int) -> Block {
    var hi: UInt64 = 0, lo: UInt64 = 0
    for k in 0..<8 {
      hi = hi << 8 | UInt64(b[at &+ k])
      lo = lo << 8 | UInt64(b[at &+ 8 &+ k])
    }
    return Block(high: hi, low: lo)
  }

  static func store(_ x: Block) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: 16)
    for k in 0..<8 {
      out[k] = UInt8(truncatingIfNeeded: x.high >> UInt64(56 &- 8 &* k))
      out[8 &+ k] = UInt8(truncatingIfNeeded: x.low >> UInt64(56 &- 8 &* k))
    }
    return out
  }

  /// The blocks of `input` (a multiple of 16 bytes, up to 64) encrypted.
  static func encryptBlocks(_ w: [UInt32], _ input: [UInt8]) -> [UInt8] {
    var s = AESCore.State(repeating: 0)
    for c in 0..<(input.count / 4) { s[c] = AESCore.word(input, 4 &* c) }
    AESCore.encrypt(&s, w)
    return AESCore.bytes(s, count: input.count / 4)
  }

  /// x times h in GF(2^128) (SP 800-38D §6.3), by masks.
  static func multiply(_ x: Block, _ h: Block) -> Block {
    var zh: UInt64 = 0, zl: UInt64 = 0
    var vh = h.high, vl = h.low
    for i in 0..<128 {
      let bit = i < 64 ? (x.high >> UInt64(63 &- i)) & 1 : (x.low >> UInt64(127 &- i)) & 1
      let m = 0 &- bit
      zh ^= vh & m
      zl ^= vl & m
      let r = 0 &- (vl & 1)
      vl = vl >> 1 | vh << 63
      vh = vh >> 1 ^ (0xE100_0000_0000_0000 & r)
    }
    return Block(high: zh, low: zl)
  }

  /// `y` with `data` (zero-padded to blocks) hashed in.
  func absorb(_ y: inout Block, _ data: [UInt8]) {
    var i = 0
    var chunk = [UInt8](repeating: 0, count: 16)
    while i < data.count {
      let n = min(16, data.count &- i)
      for k in 0..<16 { chunk[k] = k < n ? data[i &+ k] : 0 }
      let x = AESGCM.load(chunk, 0)
      y = AESGCM.multiply(Block(high: y.high ^ x.high, low: y.low ^ x.low), h)
      i &+= 16
    }
  }

  /// GHASH of `aad` and `ciphertext` with their lengths, then masked with
  /// E_K(J0): the tag.
  func tag(_ nonce: [UInt8], _ aad: [UInt8], _ ciphertext: [UInt8]) -> [UInt8] {
    var y = Block(high: 0, low: 0)
    absorb(&y, aad)
    absorb(&y, ciphertext)
    let lengths = Block(high: UInt64(aad.count) &* 8, low: UInt64(ciphertext.count) &* 8)
    y = AESGCM.multiply(Block(high: y.high ^ lengths.high, low: y.low ^ lengths.low), h)
    var j0 = nonce
    j0 += [0, 0, 0, 1]
    let mask = AESGCM.encryptBlocks(words, j0)
    var t = AESGCM.store(y)
    for k in 0..<16 { t[k] ^= mask[k] }
    return t
  }

  /// `data` XORed with the counter-mode keystream that starts at counter 2.
  func crypt(_ nonce: [UInt8], _ data: [UInt8]) -> [UInt8] {
    var out = data
    var counter: UInt32 = 2
    var i = 0
    var blocks = [UInt8](repeating: 0, count: 64)
    while i < data.count {
      let n = min(4, (data.count &- i &+ 15) / 16)
      blocks.removeAll(keepingCapacity: true)
      for _ in 0..<n {
        blocks += nonce
        blocks += [UInt8(truncatingIfNeeded: counter >> 24), UInt8(truncatingIfNeeded: counter >> 16),
                   UInt8(truncatingIfNeeded: counter >> 8), UInt8(truncatingIfNeeded: counter)]
        counter &+= 1
      }
      let stream = AESGCM.encryptBlocks(words, blocks)
      var k = 0
      while k < n &* 16 && i &+ k < data.count {
        out[i &+ k] ^= stream[k]
        k &+= 1
      }
      i &+= 64
    }
    return out
  }

  /// The ciphertext of `plaintext`, then the 16-byte tag; the nonce is 12
  /// bytes (TLS's only length).
  public func seal(_ plaintext: [UInt8], nonce: [UInt8], aad: [UInt8] = []) -> [UInt8] {
    precondition(nonce.count == 12, "an AES-GCM nonce is 12 bytes")
    let ct = crypt(nonce, plaintext)
    return ct + tag(nonce, aad, ct)
  }

  /// The plaintext of `sealed` (ciphertext then tag), or nil if the tag
  /// doesn't match, the input is shorter than a tag or the nonce isn't 12
  /// bytes. The tag is checked, in constant time, before anything is
  /// decrypted.
  public func open(_ sealed: [UInt8], nonce: [UInt8], aad: [UInt8] = []) -> [UInt8]? {
    guard nonce.count == 12, sealed.count >= 16 else { return nil }
    let ct = Array(sealed[0..<(sealed.count &- 16)])
    guard constantTimeEqual(tag(nonce, aad, ct), Array(sealed[(sealed.count &- 16)...])) else { return nil }
    return crypt(nonce, ct)
  }
}
