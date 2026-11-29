// SPDX-License-Identifier: BSD-3-Clause

// DER (X.690) and PEM (RFC 7468), as much as certificates need: a strict
// reader (definite lengths, minimal length forms, minimal integers) over a
// byte array, and base64 for a PEM block. Public data only: nothing here
// is constant time.

struct DERError: Error {}

/// One element: its tag and where its content is.
struct DERElement {
  var tag: UInt8
  var header: Int  // where its tag octet is
  var start: Int  // content
  var end: Int
}

struct DERReader {
  let bytes: [UInt8]
  var position: Int
  let limit: Int

  init(_ bytes: [UInt8]) { self.init(bytes, from: 0, to: bytes.count) }
  init(_ bytes: [UInt8], from: Int, to: Int) {
    self.bytes = bytes
    position = from
    limit = to
  }

  var atEnd: Bool { position >= limit }

  /// The next element, whatever its tag. Tags above 30 aren't used by X.509.
  mutating func next() throws(DERError) -> DERElement {
    guard position + 2 <= limit else { throw DERError() }
    let header = position
    let tag = bytes[position]
    guard tag & 0x1f != 0x1f else { throw DERError() }
    var at = position + 1
    var length = Int(bytes[at])
    at += 1
    if length & 0x80 != 0 {
      let count = length & 0x7f
      // Definite and minimal: no indefinite form, no leading zero, and
      // the long form only above 127.
      guard count >= 1, count <= 3, at + count <= limit, bytes[at] != 0 else { throw DERError() }
      length = 0
      for _ in 0..<count {
        length = length << 8 | Int(bytes[at])
        at += 1
      }
      guard length >= 128 else { throw DERError() }
    }
    guard length <= limit - at else { throw DERError() }
    position = at + length
    return DERElement(tag: tag, header: header, start: at, end: at + length)
  }

  /// The next element, which must have `tag`.
  mutating func expect(_ tag: UInt8) throws(DERError) -> DERElement {
    let e = try next()
    guard e.tag == tag else { throw DERError() }
    return e
  }

  /// A reader over `e`'s content.
  func contents(_ e: DERElement) -> DERReader { DERReader(bytes, from: e.start, to: e.end) }
  func value(_ e: DERElement) -> [UInt8] { Array(bytes[e.start..<e.end]) }

  /// An INTEGER's magnitude, big-endian with no leading zero; nil if
  /// negative or not minimal.
  func unsigned(_ e: DERElement) -> [UInt8]? {
    guard e.tag == 0x02, e.end > e.start else { return nil }
    var v = Array(bytes[e.start..<e.end])
    if v[0] & 0x80 != 0 { return nil }
    if v.count > 1, v[0] == 0, v[1] & 0x80 == 0 { return nil }
    if v[0] == 0, v.count > 1 { v.removeFirst() }
    return v
  }
}

enum Base64 {
  /// The bytes `text` (base64, whitespace skipped) encodes; nil if malformed.
  static func decode(_ text: ArraySlice<UInt8>) -> [UInt8]? {
    var out: [UInt8] = []
    var accumulator: UInt32 = 0
    var bits = 0
    var padding = 0
    for c in text {
      let v: UInt32
      switch c {
      case 0x41...0x5a: v = UInt32(c) - 0x41
      case 0x61...0x7a: v = UInt32(c) - 0x61 + 26
      case 0x30...0x39: v = UInt32(c) - 0x30 + 52
      case 0x2b: v = 62
      case 0x2f: v = 63
      case 0x3d:
        padding += 1
        continue
      case 0x20, 0x0a, 0x0d, 0x09: continue
      default: return nil
      }
      if padding > 0 { return nil }
      accumulator = accumulator << 6 | v
      bits += 6
      if bits >= 8 {
        bits -= 8
        out.append(UInt8(truncatingIfNeeded: accumulator >> UInt32(bits)))
        accumulator &= (1 << UInt32(bits)) - 1
      }
    }
    return padding <= 2 ? out : nil
  }
}

enum PEM {
  /// The DER of each `-----BEGIN CERTIFICATE-----` block in `text`; text
  /// between blocks is skipped (a bundle's comments). nil if a block is
  /// malformed.
  static func certificates(_ text: [UInt8]) -> [[UInt8]]? {
    let begin = Array("-----BEGIN CERTIFICATE-----".utf8)
    let end = Array("-----END CERTIFICATE-----".utf8)
    var found: [[UInt8]] = []
    var at = 0
    while let b = find(begin, in: text, from: at) {
      let bodyStart = b + begin.count
      guard let e = find(end, in: text, from: bodyStart),
            let der = Base64.decode(text[bodyStart..<e]) else { return nil }
      found.append(der)
      at = e + end.count
    }
    return found
  }

  static func find(_ needle: [UInt8], in text: [UInt8], from: Int) -> Int? {
    guard text.count >= needle.count else { return nil }
    var i = from
    while i + needle.count <= text.count {
      var j = 0
      while j < needle.count, text[i + j] == needle[j] { j += 1 }
      if j == needle.count { return i }
      i += 1
    }
    return nil
  }
}
