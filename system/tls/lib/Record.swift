// SPDX-License-Identifier: BSD-3-Clause

// TLS 1.3's key schedule (RFC 8446 §7.1) and record protection (§5.2):
// HKDF-Expand-Label over HMAC-SHA-256, and the AEAD of one direction,
// keyed from a traffic secret, with its nonce the IV XOR the record's
// sequence number. The suites are the two that hash with SHA-256:
// TLS_AES_128_GCM_SHA256 and TLS_CHACHA20_POLY1305_SHA256. Secrets pass
// only through TDCrypto's constant-time code.

import TDCrypto

enum Suite {
  static let aes128gcm: UInt16 = 0x1301
  static let chacha20poly1305: UInt16 = 0x1303
}

enum Schedule {
  /// HKDF-Expand-Label(secret, label, context, length): "tls13 " and the
  /// label, and the context, each with a length prefix, as HkdfLabel.
  static func expandLabel(_ secret: [UInt8], _ label: String, _ context: [UInt8], _ length: Int) -> [UInt8] {
    var info: [UInt8] = [UInt8(length >> 8), UInt8(length & 0xff)]
    let full = Array("tls13 ".utf8) + Array(label.utf8)
    info.append(UInt8(full.count))
    info += full
    info.append(UInt8(context.count))
    info += context
    return HKDFSHA256.expand(prk: secret, info: info, length: length)
  }

  /// Derive-Secret(secret, label, transcript hash).
  static func derive(_ secret: [UInt8], _ label: String, _ transcriptHash: [UInt8]) -> [UInt8] {
    expandLabel(secret, label, transcriptHash, 32)
  }

  static let zeros = [UInt8](repeating: 0, count: 32)
  static let emptyHash = SHA256.hash([])
}

/// One direction's record protection.
struct Protection {
  enum Kind {
    case aes(AESGCM)
    case chacha([UInt8])
  }

  var kind: Kind
  var iv: [UInt8]
  var sequence: UInt64 = 0
  var secret: [UInt8]
  let suite: UInt16

  init(secret: [UInt8], suite: UInt16) {
    self.secret = secret
    self.suite = suite
    iv = Schedule.expandLabel(secret, "iv", [], 12)
    if suite == Suite.aes128gcm {
      kind = .aes(AESGCM(key: Schedule.expandLabel(secret, "key", [], 16)))
    } else {
      kind = .chacha(Schedule.expandLabel(secret, "key", [], 32))
    }
  }

  /// The traffic secret after a KeyUpdate (§7.2).
  func next() -> Protection {
    Protection(secret: Schedule.expandLabel(secret, "traffic upd", [], 32), suite: suite)
  }

  func nonce() -> [UInt8] {
    var n = iv
    for i in 0..<8 { n[11 - i] ^= UInt8(truncatingIfNeeded: sequence >> UInt64(8 * i)) }
    return n
  }

  /// The record carrying `content` of `type`: header, then the sealed inner
  /// plaintext (content, type, no padding).
  mutating func protect(type: UInt8, _ content: [UInt8]) -> [UInt8] {
    let length = content.count + 1 + 16
    let header: [UInt8] = [23, 3, 3, UInt8(length >> 8), UInt8(length & 0xff)]
    let plain = content + [type]
    let sealed: [UInt8]
    switch kind {
    case .aes(let g): sealed = g.seal(plain, nonce: nonce(), aad: header)
    case .chacha(let k): sealed = ChaCha20Poly1305.seal(plain, key: k, nonce: nonce(), aad: header)
    }
    sequence &+= 1
    return header + sealed
  }

  /// The content type and content of a record's body, or nil if it doesn't
  /// authenticate or is all padding.
  mutating func unprotect(header: [UInt8], body: [UInt8]) -> (UInt8, [UInt8])? {
    let plain: [UInt8]?
    switch kind {
    case .aes(let g): plain = g.open(body, nonce: nonce(), aad: header)
    case .chacha(let k): plain = ChaCha20Poly1305.open(body, key: k, nonce: nonce(), aad: header)
    }
    sequence &+= 1
    guard var p = plain else { return nil }
    while let last = p.last, last == 0 { p.removeLast() }
    guard let type = p.popLast() else { return nil }
    return (type, p)
  }
}
