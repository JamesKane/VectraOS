// SPDX-License-Identifier: BSD-3-Clause

// The root store and the chain check (RFC 5280 §6, as TLS 1.3 uses it).
// The store is the certificates of a PEM file the service gives the
// library (D190). A chain is the server's list, leaf first, each
// certificate issued by the next; it ends in a root of the store, or in
// a certificate a root of the store issued. The check covers names
// matching issuer to subject byte for byte, each signature, validity at
// the time given, basicConstraints (CA, path length), keyUsage and the
// leaf's extended key usage and names. Not done: revocation, name
// constraints and policies (a critical one fails the certificate),
// certificate transparency.

public struct TrustStore {
  var roots: [Certificate]

  public init(roots: [Certificate] = []) { self.roots = roots }

  /// The certificates in a PEM bundle.
  public init(pem: [UInt8]) throws(CertificateError) {
    guard let blocks = PEM.certificates(pem) else { throw CertificateError.malformed }
    roots = []
    for der in blocks { roots.append(try Certificate(der: der)) }
  }

  public var count: Int { roots.count }

  /// The leaf of `chain` (DER certificates, leaf first) if it is a chain to a
  /// root of the store for the server `name` at `now` (Unix seconds).
  public func validate(chain: [[UInt8]], name: [UInt8], now: Int64) throws(CertificateError) -> Certificate {
    guard !chain.isEmpty else { throw CertificateError.malformed }
    guard chain.count <= 8 else { throw CertificateError.tooDeep }
    var certs: [Certificate] = []
    for der in chain { certs.append(try Certificate(der: der)) }

    for c in certs {
      guard now >= c.notBefore else { throw CertificateError.notYetValid }
      guard now <= c.notAfter else { throw CertificateError.expired }
    }
    // Each certificate is issued by the next.
    for i in 0..<(certs.count - 1) {
      try TrustStore.check(certs[i], issuedBy: certs[i + 1], intermediates: i)
    }
    // And the last by a root, or is one.
    let last = certs[certs.count - 1]
    var anchored = false
    for root in roots {
      if root.der == last.der {
        anchored = true
        break
      }
      guard root.subject == last.issuer, now >= root.notBefore, now <= root.notAfter else { continue }
      if (try? TrustStore.check(last, issuedBy: root, intermediates: certs.count - 1)) != nil {
        anchored = true
        break
      }
    }
    guard anchored else { throw CertificateError.untrusted }

    let leaf = certs[0]
    guard leaf.serverAuth else { throw CertificateError.wrongUse }
    guard leaf.covers(name) else { throw CertificateError.wrongName }
    return leaf
  }

  /// `c` is signed by `issuer`, which may sign certificates and has room
  /// for `intermediates` CAs between it and the leaf.
  static func check(_ c: Certificate, issuedBy issuer: Certificate, intermediates: Int) throws(CertificateError) {
    guard c.issuer == issuer.subject else { throw CertificateError.untrusted }
    guard issuer.hasBasicConstraints, issuer.isCA else { throw CertificateError.notCA }
    if let usage = issuer.keyUsage, usage & 0x0400 == 0 { throw CertificateError.notCA }  // keyCertSign
    if let limit = issuer.pathLength, intermediates > limit { throw CertificateError.notCA }
    switch c.scheme {
    case .unsupported: throw CertificateError.unsupportedSignature
    default: break
    }
    if case .unsupported = issuer.key { throw CertificateError.unsupportedKey }
    guard verifyCertificateSignature(c.scheme, key: issuer.key, message: c.tbs, signature: c.signature) else {
      throw CertificateError.badSignature
    }
  }
}
