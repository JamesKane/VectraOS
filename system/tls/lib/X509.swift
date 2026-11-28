// SPDX-License-Identifier: BSD-3-Clause

// X.509 v3 certificates (RFC 5280), read as far as a TLS client's chain
// check needs: names as their DER (compared byte for byte), the
// validity, the key (RSA, or ECDSA on P-256), the signature, and the
// extensions basicConstraints, keyUsage, extendedKeyUsage and
// subjectAltName. A critical extension it doesn't process (name
// constraints, policy constraints, ...) fails the certificate. Public data
// only: nothing here is constant time.

import TDCrypto

public enum CertificateError: Error, Equatable {
  case malformed
  case unsupportedKey  // a curve or key type the client has no verifier for
  case unsupportedSignature
  case criticalExtension  // a critical extension this reader doesn't process
  case notYetValid
  case expired
  case badSignature
  case notCA  // an issuer that isn't one, or past its path length
  case untrusted  // no chain to a root in the store
  case wrongName  // the leaf's names don't cover the server's
  case wrongUse  // an extended key usage that isn't server authentication
  case tooDeep
}

enum CertKey {
  case rsa(RSAPublicKey)
  case p256([UInt8])  // 65 bytes, uncompressed
  case unsupported
}

enum SignatureScheme {
  case rsaPKCS1(RSAHash)
  case ecdsa(RSAHash)  // the hash is the digest's, any curve's order is the key's
  case unsupported
}

func digest(_ hash: RSAHash, _ data: [UInt8]) -> [UInt8] {
  switch hash {
  case .sha256: return SHA256.hash(data)
  case .sha384: return SHA384.hash(data)
  case .sha512: return SHA512.hash(data)
  }
}

/// Whether `signature` is `key`'s over `message`, by `scheme`.
func verifyCertificateSignature(_ scheme: SignatureScheme, key: CertKey, message: [UInt8], signature: [UInt8]) -> Bool {
  switch (scheme, key) {
  case (.rsaPKCS1(let h), .rsa(let k)):
    return k.verifyPKCS1v15(digest: digest(h, message), hash: h, signature: signature)
  case (.ecdsa(let h), .p256(let point)):
    guard let (r, s) = ecdsaSignature(signature) else { return false }
    return ECDSAP256.verify(publicKey: point, digest: digest(h, message), r: r, s: s)
  default: return false
  }
}

/// r and s of an ECDSA-Sig-Value (SEQUENCE of two INTEGERs), strictly DER.
func ecdsaSignature(_ der: [UInt8]) -> ([UInt8], [UInt8])? {
  var outer = DERReader(der)
  guard let seq = try? outer.expect(0x30), outer.atEnd else { return nil }
  var inner = outer.contents(seq)
  guard let re = try? inner.expect(0x02), let se = try? inner.expect(0x02), inner.atEnd,
        let r = outer.unsigned(re), let s = outer.unsigned(se) else { return nil }
  return (r, s)
}

public struct Certificate {
  public let der: [UInt8]
  let tbs: [UInt8]
  let scheme: SignatureScheme
  let signature: [UInt8]
  let issuer: [UInt8]
  let subject: [UInt8]
  let notBefore: Int64
  let notAfter: Int64
  let key: CertKey
  var isCA = false
  var pathLength: Int? = nil
  var keyUsage: UInt16? = nil  // the bit string's first two bytes
  var serverAuth = true  // the extended key usage allows it, or there is none
  var dnsNames: [[UInt8]] = []
  var addresses: [[UInt8]] = []
  var hasBasicConstraints = false

  public init(der: [UInt8]) throws(CertificateError) {
    self.der = der
    do {
      var top = DERReader(der)
      let cert = try top.expect(0x30)
      guard top.atEnd else { throw CertificateError.malformed }
      var body = top.contents(cert)
      let tbsElement = try body.expect(0x30)
      tbs = Array(der[tbsElement.header..<tbsElement.end])
      let outerAlgorithm = try body.expect(0x30)
      let signatureBits = try body.expect(0x03)
      guard body.atEnd, signatureBits.end - signatureBits.start >= 1, der[signatureBits.start] == 0 else {
        throw CertificateError.malformed
      }
      signature = Array(der[(signatureBits.start + 1)..<signatureBits.end])
      scheme = Certificate.scheme(body.contents(outerAlgorithm))

      var t = body.contents(tbsElement)
      var field = try t.next()
      if field.tag == 0xa0 {  // version: must be v3 (2) for extensions
        var v = t.contents(field)
        let version = try v.expect(0x02)
        guard version.end == version.start + 1, der[version.start] == 2 else { throw CertificateError.malformed }
        field = try t.next()
      } else {
        throw CertificateError.malformed  // v1 certificates have no CA flag
      }
      guard field.tag == 0x02 else { throw CertificateError.malformed }  // serial
      let innerAlgorithm = try t.expect(0x30)
      guard der[innerAlgorithm.start..<innerAlgorithm.end] == der[outerAlgorithm.start..<outerAlgorithm.end] else {
        throw CertificateError.malformed
      }
      let issuerElement = try t.expect(0x30)
      issuer = Array(der[issuerElement.header..<issuerElement.end])
      let validity = try t.expect(0x30)
      var vr = t.contents(validity)
      notBefore = try Certificate.time(der, try vr.next())
      notAfter = try Certificate.time(der, try vr.next())
      guard vr.atEnd else { throw CertificateError.malformed }
      let subjectElement = try t.expect(0x30)
      subject = Array(der[subjectElement.header..<subjectElement.end])
      let spki = try t.expect(0x30)
      key = try Certificate.key(DERReader(der, from: spki.start, to: spki.end))
      var extensionsElement: DERElement? = nil
      while !t.atEnd {
        let e = try t.next()
        if e.tag == 0xa3 { extensionsElement = e }  // [3] extensions; [1], [2] unique ids are skipped
      }
      if let x = extensionsElement {
        var list = t.contents(x)
        let seq = try list.expect(0x30)
        guard list.atEnd else { throw CertificateError.malformed }
        try parseExtensions(DERReader(der, from: seq.start, to: seq.end))
      }
    } catch let e as CertificateError {
      throw e
    } catch {
      throw CertificateError.malformed
    }
  }

  mutating func parseExtensions(_ list: DERReader) throws(CertificateError) {
    var list = list
    do {
      var seen: [[UInt8]] = []
      while !list.atEnd {
        let ext = try list.expect(0x30)
        var r = list.contents(ext)
        let oid = list.value(try r.expect(0x06))
        var critical = false
        var e = try r.next()
        if e.tag == 0x01 {
          guard e.end == e.start + 1 else { throw CertificateError.malformed }
          critical = der[e.start] != 0
          e = try r.next()
        }
        guard e.tag == 0x04, r.atEnd, !seen.contains(oid) else { throw CertificateError.malformed }
        seen.append(oid)
        var v = DERReader(der, from: e.start, to: e.end)
        switch oid {
        case [0x55, 0x1d, 0x13]:  // basicConstraints
          let seq = try v.expect(0x30)
          var b = v.contents(seq)
          hasBasicConstraints = true
          if !b.atEnd {
            var item = try b.next()
            if item.tag == 0x01 {
              guard item.end == item.start + 1 else { throw CertificateError.malformed }
              isCA = der[item.start] != 0
              if !b.atEnd { item = try b.next() } else { break }
            }
            if item.tag == 0x02, let n = v.unsigned(item), n.count <= 2 {
              pathLength = n.reduce(0) { $0 << 8 | Int($1) }
            }
          }
        case [0x55, 0x1d, 0x0f]:  // keyUsage
          let bits = try v.expect(0x03)
          guard bits.end - bits.start >= 2 else { throw CertificateError.malformed }
          var u = UInt16(der[bits.start + 1]) << 8
          if bits.end - bits.start >= 3 { u |= UInt16(der[bits.start + 2]) }
          keyUsage = u
        case [0x55, 0x1d, 0x25]:  // extendedKeyUsage
          let seq = try v.expect(0x30)
          var u = v.contents(seq)
          serverAuth = false
          while !u.atEnd {
            let purpose = v.value(try u.expect(0x06))
            if purpose == [0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01] || purpose == [0x55, 0x1d, 0x25, 0x00] {
              serverAuth = true
            }
          }
        case [0x55, 0x1d, 0x11]:  // subjectAltName
          let seq = try v.expect(0x30)
          var names = v.contents(seq)
          while !names.atEnd {
            let n = try names.next()
            if n.tag == 0x82 { dnsNames.append(v.value(n)) }
            if n.tag == 0x87 { addresses.append(v.value(n)) }
          }
        case [0x55, 0x1d, 0x0e], [0x55, 0x1d, 0x23], [0x55, 0x1d, 0x20], [0x55, 0x1d, 0x1f],
             [0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x01], [0x2b, 0x06, 0x01, 0x04, 0x01, 0xd6, 0x79, 0x02, 0x04, 0x02]:
          break  // key identifiers, policies, CRL points, AIA, SCTs: nothing here depends on them
        default:
          if critical { throw CertificateError.criticalExtension }
        }
      }
    } catch let e as CertificateError {
      throw e
    } catch {
      throw CertificateError.malformed
    }
  }

  // MARK: Algorithms

  static func scheme(_ algorithm: DERReader) -> SignatureScheme {
    var r = algorithm
    guard let oid = try? r.expect(0x06) else { return .unsupported }
    let o = Array(r.bytes[oid.start..<oid.end])
    let rsa: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01]
    if o.count == 9, o.starts(with: rsa) {
      switch o[8] {
      case 11: return .rsaPKCS1(.sha256)
      case 12: return .rsaPKCS1(.sha384)
      case 13: return .rsaPKCS1(.sha512)
      default: return .unsupported  // 10 is RSASSA-PSS; 5 is SHA-1
      }
    }
    let ecdsa: [UInt8] = [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03]
    if o.count == 8, o.starts(with: ecdsa) {
      switch o[7] {
      case 2: return .ecdsa(.sha256)
      case 3: return .ecdsa(.sha384)
      case 4: return .ecdsa(.sha512)
      default: return .unsupported
      }
    }
    return .unsupported
  }

  static func key(_ spki: DERReader) throws(CertificateError) -> CertKey {
    var r = spki
    do {
      let algorithm = try r.expect(0x30)
      let bits = try r.expect(0x03)
      guard r.atEnd, bits.end > bits.start, r.bytes[bits.start] == 0 else { throw CertificateError.malformed }
      var a = r.contents(algorithm)
      let oid = r.value(try a.expect(0x06))
      let content = Array(r.bytes[(bits.start + 1)..<bits.end])
      if oid == [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01] {  // rsaEncryption
        var k = DERReader(content)
        let seq = try k.expect(0x30)
        var parts = k.contents(seq)
        guard k.atEnd, let n = k.unsigned(try parts.expect(0x02)), let e = k.unsigned(try parts.expect(0x02)),
              parts.atEnd else { throw CertificateError.malformed }
        guard let key = RSAPublicKey(modulus: n, exponent: e) else { return .unsupported }
        return .rsa(key)
      }
      if oid == [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01] {  // id-ecPublicKey
        let curve = a.atEnd ? [] : a.value(try a.expect(0x06))
        if curve == [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07], content.count == 65, content[0] == 4 {
          return .p256(content)
        }
        return .unsupported  // P-384, P-521, named by anything else
      }
      return .unsupported
    } catch let e as CertificateError {
      throw e
    } catch {
      throw CertificateError.malformed
    }
  }

  /// UTCTime (YYMMDDHHMMSSZ, 50 is 1950) or GeneralizedTime
  /// (YYYYMMDDHHMMSSZ) as Unix seconds.
  static func time(_ der: [UInt8], _ e: DERElement) throws(CertificateError) -> Int64 {
    let t = Array(der[e.start..<e.end])
    let digits = e.tag == 0x17 ? 12 : 14
    guard e.tag == 0x17 || e.tag == 0x18, t.count == digits + 1, t[digits] == 0x5a else { throw CertificateError.malformed }
    func n(_ at: Int, _ count: Int) throws(CertificateError) -> Int64 {
      var v: Int64 = 0
      for i in at..<(at + count) {
        guard t[i] >= 0x30, t[i] <= 0x39 else { throw CertificateError.malformed }
        v = v * 10 + Int64(t[i] - 0x30)
      }
      return v
    }
    var year: Int64
    var at = 0
    if e.tag == 0x17 {
      year = try n(0, 2)
      year += year >= 50 ? 1900 : 2000
      at = 2
    } else {
      year = try n(0, 4)
      at = 4
    }
    let month = try n(at, 2), day = try n(at + 2, 2)
    let hour = try n(at + 4, 2), minute = try n(at + 6, 2), second = try n(at + 8, 2)
    guard month >= 1, month <= 12, day >= 1, day <= 31, hour < 24, minute < 60, second <= 60 else {
      throw CertificateError.malformed
    }
    // Days from 1970-01-01 (Howard Hinnant's civil calendar).
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let days = era * 146097 + doe - 719468
    return days * 86400 + hour * 3600 + minute * 60 + second
  }

  // MARK: Names

  /// Whether this certificate's subjectAltName covers `name`: a host name
  /// (case-insensitive, with `*` standing for the whole first label) or an
  /// IPv4 address in dotted form. The subject's common name is never
  /// consulted (RFC 9110 §4.3.4, RFC 6125 §6.4.4).
  public func covers(_ name: [UInt8]) -> Bool {
    if let address = Certificate.ipv4(name) {
      return addresses.contains(address)
    }
    let want = Certificate.lowercased(name)
    guard !want.isEmpty, want.last != 0x2e else { return false }
    for pattern in dnsNames {
      let p = Certificate.lowercased(pattern)
      if p == want { return true }
      if p.count > 2, p[0] == 0x2a, p[1] == 0x2e, !p[2...].contains(0x2a) {
        // *.example.com covers one label: a.example.com, not a.b.example.com or example.com.
        if let dot = want.firstIndex(of: 0x2e), dot > 0, want[dot...].elementsEqual(p[1...]), p[2...].contains(0x2e) {
          return true
        }
      }
    }
    return false
  }

  static func lowercased(_ s: [UInt8]) -> [UInt8] { s.map { $0 >= 0x41 && $0 <= 0x5a ? $0 + 32 : $0 } }

  /// The four bytes of "a.b.c.d", or nil if it isn't one.
  static func ipv4(_ s: [UInt8]) -> [UInt8]? {
    var out: [UInt8] = []
    var value = 0, digits = 0
    for c in s {
      if c >= 0x30, c <= 0x39 {
        value = value * 10 + Int(c - 0x30)
        digits += 1
        if digits > 3 || value > 255 { return nil }
      } else if c == 0x2e, digits > 0 {
        out.append(UInt8(value))
        value = 0
        digits = 0
      } else {
        return nil
      }
    }
    guard digits > 0 else { return nil }
    out.append(UInt8(value))
    return out.count == 4 ? out : nil
  }
}
