// SPDX-License-Identifier: BSD-3-Clause

// ECDSA over P-256 (crypto/lib/P256.swift): every Wycheproof
// ecdsa_secp256r1_sha256 case (data/wycheproof: modified and BER-encoded
// signatures, r and s at and past n, small r and s, points at infinity in
// Shamir's trick, edge-case keys), whose DER the test reads strictly (the
// verifier takes r and s, as the X.509 reader hands them: encodings that
// aren't strict DER are refused here, by the test's reader), and
// signatures made by 9front's libsec, which ours must accept and must
// refuse once changed. TODHCHAI_CRYPTO_CASES=N runs N random cases instead
// of 300 (at most 60 are run).

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import LibsecOracle
@testable import TDCrypto
import Testing

/// SEQUENCE { INTEGER r, INTEGER s } in strict DER: minimal lengths, minimal positive integers.
func derSignature(_ b: [UInt8]) -> (r: [UInt8], s: [UInt8])? {
  var at = 0
  func length() -> Int? {
    guard at < b.count else { return nil }
    let first = b[at]
    at += 1
    if first < 0x80 { return Int(first) }
    let n = Int(first & 0x7F)
    guard n >= 1, n <= 2, at + n <= b.count, b[at] != 0 else { return nil }
    var v = 0
    for i in 0..<n { v = v << 8 | Int(b[at + i]) }
    at += n
    return v >= 0x80 ? v : nil
  }
  func integer() -> [UInt8]? {
    guard at < b.count, b[at] == 2 else { return nil }
    at += 1
    guard let n = length(), n >= 1, at + n <= b.count else { return nil }
    let v = Array(b[at..<(at + n)])
    at += n
    if v[0] & 0x80 != 0 { return nil }
    if v.count > 1, v[0] == 0, v[1] & 0x80 == 0 { return nil }
    return v
  }
  guard b.count > 2, b[0] == 0x30 else { return nil }
  at = 1
  guard let total = length(), at + total == b.count, let r = integer(), let s = integer(), at == b.count else { return nil }
  return (r, s)
}

struct ECDSAGroup: Decodable {
  struct Key: Decodable { let uncompressed: String }
  struct Case: Decodable {
    let tcId: Int
    let msg: String
    let sig: String
    let result: String
  }
  let publicKey: Key
  let tests: [Case]
}

@Test func ecdsaPassesWycheproof() throws {
  let data = try #require(FileManager.default.contents(atPath: repository + "/data/wycheproof/ecdsa_secp256r1_sha256_test.json"))
  struct File: Decodable { let testGroups: [ECDSAGroup] }
  let file = try JSONDecoder().decode(File.self, from: data)
  var valid = 0, invalid = 0
  for group in file.testGroups {
    let key = unhex(group.publicKey.uncompressed)
    for t in group.tests {
      let digest = SHA256.hash(unhex(t.msg))
      var ok = false
      if let (r, s) = derSignature(unhex(t.sig)) { ok = ECDSAP256.verify(publicKey: key, digest: digest, r: r, s: s) }
      #expect(ok == (t.result == "valid"), "case \(t.tcId)")
      if t.result == "valid" { valid += 1 } else { invalid += 1 }
    }
  }
  #expect(valid == 174 && invalid == 310)
}

@Test func ecdsaTakesDigestsOfAnyLength() {
  // A key and a signature of libsec's, over digests cut and padded as FIPS 186 says.
  var g = Generator(state: 0x4543_4453_41)
  var priv = bytes(32, &g)
  priv[0] &= 0x7F
  var pub = [UInt8](repeating: 0, count: 65)
  #expect(libsec_p256_mul(priv, nil, &pub) == 0)
  for length in [20, 28, 31, 32, 48, 64] {
    let digest = bytes(length, &g)
    var r = [UInt8](repeating: 0, count: 32), s = [UInt8](repeating: 0, count: 32)
    #expect(libsec_ecdsa_p256_sign(priv, digest, digest.count, &r, &s) == 0)
    #expect(ECDSAP256.verify(publicKey: pub, digest: digest, r: r, s: s), "length \(length)")
    #expect(libsec_ecdsa_p256_verify(pub, digest, digest.count, r, s) == 1)
    // Only the leftmost 256 bits count.
    if length > 32 { #expect(ECDSAP256.verify(publicKey: pub, digest: Array(digest.prefix(32)), r: r, s: s)) }
    // Leading zeros of r and s are allowed.
    #expect(ECDSAP256.verify(publicKey: pub, digest: digest, r: [0, 0] + r, s: [0] + s))
  }
}

@Test func ecdsaAgreesWithLibsecOnItsSignaturesAndOnChangedOnes() {
  var g = Generator(state: 0x4543_4453_4153)
  for i in 0..<min(randomCases, 60) {
    var priv = bytes(32, &g)
    priv[0] &= 0x7F
    var pub = [UInt8](repeating: 0, count: 65)
    #expect(libsec_p256_mul(priv, nil, &pub) == 0)
    let digest = SHA256.hash(bytes(Int.random(in: 0...200, using: &g), &g))
    var r = [UInt8](repeating: 0, count: 32), s = [UInt8](repeating: 0, count: 32)
    #expect(libsec_ecdsa_p256_sign(priv, digest, 32, &r, &s) == 0)
    #expect(ECDSAP256.verify(publicKey: pub, digest: digest, r: r, s: s), "case \(i)")
    // A changed signature, digest or key: both say no.
    var r2 = r, s2 = s, d2 = digest
    r2[Int.random(in: 0..<32, using: &g)] ^= UInt8(1 << Int.random(in: 0..<8, using: &g))
    s2[Int.random(in: 0..<32, using: &g)] ^= UInt8(1 << Int.random(in: 0..<8, using: &g))
    d2[Int.random(in: 0..<32, using: &g)] ^= 1
    for (dd, rr, ss) in [(digest, r2, s), (digest, r, s2), (d2, r, s)] {
      let theirs = libsec_ecdsa_p256_verify(pub, dd, 32, rr, ss) == 1
      #expect(ECDSAP256.verify(publicKey: pub, digest: dd, r: rr, s: ss) == theirs, "changed, case \(i)")
      #expect(!theirs)
    }
    var other = pub
    other[1 + Int.random(in: 0..<32, using: &g)] ^= 1
    #expect(!ECDSAP256.verify(publicKey: other, digest: digest, r: r, s: s), "off the curve, case \(i)")
  }
}
