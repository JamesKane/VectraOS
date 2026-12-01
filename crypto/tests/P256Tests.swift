// SPDX-License-Identifier: BSD-3-Clause

// P-256 (crypto/lib/P256.swift): the base point's multiples, SP 800-56A's
// invalid-input rules, every Wycheproof ECDH case with an encoded point
// (data/wycheproof: invalid curve attacks, wrong curves, edge-case
// scalars), the field's laws, and 9front's libsec (ecmul over libmp) on
// random scalars and points. TODHCHAI_CRYPTO_CASES=N runs N random cases
// instead of 300 (libsec's multiplication is slow: at most 60 are run).

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import LibsecOracle
@testable import TDCrypto
import Testing

let p256Order = "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551"
let p256Base = "046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"

@Test func p256MultiplesOfTheBasePoint() {
  #expect(hex(P256.publicKey(privateKey: unhex(String(repeating: "00", count: 31) + "01"))!) == p256Base)
  // SEC 1's / NIST's 2G and 3G.
  #expect(hex(P256.publicKey(privateKey: unhex(String(repeating: "00", count: 31) + "02"))!)
    == "047cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc47669978" + "07775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1")
  #expect(hex(P256.publicKey(privateKey: unhex(String(repeating: "00", count: 31) + "03"))!)
    == "045ecbe4d1a6330a44c8f7ef951d4bf165e6c6b721efada985fb41661bc6e7fd6c" + "8734640c4998ff7e374b06ce1a64a2ecd82ab036384fb83d9a79b127a27d5032")
  // (n - 1)G is -G: the same x, the other y.
  var minus = unhex(p256Order)
  minus[31] -= 1
  let m = P256.publicKey(privateKey: minus)!
  let base = unhex(p256Base)
  #expect(Array(m[1..<33]) == Array(base[1..<33]))
  #expect(Array(m[33..<65]) != Array(base[33..<65]))
}

@Test func p256RefusesBadKeysAndPoints() {
  let zero = [UInt8](repeating: 0, count: 32)
  #expect(P256.publicKey(privateKey: zero) == nil)
  #expect(P256.publicKey(privateKey: unhex(p256Order)) == nil)
  #expect(P256.publicKey(privateKey: [UInt8](repeating: 0xFF, count: 32)) == nil)
  #expect(P256.publicKey(privateKey: [1, 2, 3]) == nil)
  #expect(!P256.isValidPrivateKey(zero) && P256.isValidPrivateKey(unhex(String(repeating: "00", count: 31) + "01")))
  let k = unhex("0612465c89a023ab17855b0a6bcebfd3febb53aef84138647b5352e02c10c346")
  let good = unhex(p256Base)
  #expect(P256.ecdh(privateKey: k, peerPublic: good) != nil)
  var offCurve = good
  offCurve[64] ^= 1
  #expect(P256.ecdh(privateKey: k, peerPublic: offCurve) == nil)
  #expect(P256.ecdh(privateKey: k, peerPublic: Array(good.dropLast())) == nil)
  var compressed = Array(good[0..<33])
  compressed[0] = 2
  #expect(P256.ecdh(privateKey: k, peerPublic: compressed) == nil)
  var bad = good
  bad[0] = 5
  #expect(P256.ecdh(privateKey: k, peerPublic: bad) == nil)
  // A coordinate not below p, with the same residue: refused, not reduced.
  var big = good
  for i in 0..<32 { big[1 + i] = 0xFF }
  #expect(P256.ecdh(privateKey: k, peerPublic: big) == nil)
  #expect(P256.ecdh(privateKey: zero, peerPublic: good) == nil)
}

@Test func p256FieldLaws() {
  let f = Mont256.p, n = Mont256.n
  var g = Generator(state: 0x5032_3536)
  for field in [f, n] {
    for _ in 0..<50 {
      let a = Mont256.reduce(Mont256.load(bytes(32, &g)), top: 0, field.m)
      let b = Mont256.reduce(Mont256.load(bytes(32, &g)), top: 0, field.m)
      let am = field.toMont(a), bm = field.toMont(b)
      #expect(words(field.fromMont(field.mul(am, bm))) == words(field.fromMont(field.mul(bm, am))))
      #expect(words(field.fromMont(field.sub(field.add(am, bm), bm))) == words(a))
      // a * a^-1 = 1 for a != 0.
      if Mont256.isZero(a) == 0 {
        var e = field.m
        e[0] -= 2
        #expect(words(field.fromMont(field.mul(am, field.pow(am, e)))) == [1, 0, 0, 0])
      }
    }
  }
}

struct ECDHCase: Decodable {
  let tcId: Int
  let `public`: String
  let `private`: String
  let shared: String
  let result: String
}

@Test func p256PassesWycheproofECDH() {
  var valid = 0, invalid = 0
  for group in wycheproof("ecdh_secp256r1_ecpoint_test.json", ECDHCase.self).testGroups {
    for t in group.tests {
      // The private value is a signed integer's hex: drop the leading zeros, pad on the left.
      var k = unhex(t.private)
      while k.first == 0, k.count > 1 { k.removeFirst() }
      guard k.count <= 32 else { continue }
      k = [UInt8](repeating: 0, count: 32 - k.count) + k
      let got = P256.ecdh(privateKey: k, peerPublic: unhex(t.public))
      switch t.result {
      case "valid":
        #expect(got.map(hex) == t.shared, "case \(t.tcId)")
        valid += 1
      case "invalid":
        #expect(got == nil, "case \(t.tcId)")
        invalid += 1
      default:
        // Acceptable: a compressed point, which we don't take.
        #expect(got == nil || got.map(hex) == t.shared, "case \(t.tcId)")
      }
    }
  }
  #expect(valid > 300 && invalid > 20)
}

@Test func p256SameAsLibsecOnRandomScalarsAndPoints() {
  var g = Generator(state: 0x5032_3536_4543)
  for i in 0..<min(randomCases, 60) {
    var k = bytes(32, &g)
    k[0] &= 0x7F  // below n
    if i == 0 { k = unhex(String(repeating: "00", count: 31) + "01") }
    if i == 1 { k = unhex("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550") }  // n - 1
    var theirs = [UInt8](repeating: 0, count: 65)
    #expect(libsec_p256_mul(k, nil, &theirs) == 0)
    #expect(P256.publicKey(privateKey: k).map(hex) == hex(theirs), "publicKey, case \(i)")
    // A shared secret: the product with a random point of the curve.
    var j = bytes(32, &g)
    j[0] &= 0x7F
    var peer = [UInt8](repeating: 0, count: 65), product = [UInt8](repeating: 0, count: 65)
    #expect(libsec_p256_mul(j, nil, &peer) == 0)
    #expect(libsec_p256_mul(k, peer, &product) == 0)
    #expect(P256.ecdh(privateKey: k, peerPublic: peer).map(hex) == hex(Array(product[1..<33])), "ecdh, case \(i)")
  }
}
func words(_ a: U256) -> [UInt64] { [a[0], a[1], a[2], a[3]] }

/// The oracle's own known answers, so a fault in its shim fails here and not as a disagreement with ours.
@Test func libsecsPublicKeyOracleKnowsTheKnownAnswers() {
  var out = [UInt8](repeating: 0, count: 65)
  #expect(libsec_p256_mul(unhex(String(repeating: "00", count: 31) + "01"), nil, &out) == 0)
  #expect(hex(out) == p256Base)
  #expect(libsec_p256_mul(unhex(String(repeating: "00", count: 31) + "02"), nil, &out) == 0)
  #expect(hex(out) == "047cf27b188d034f7e8a52380304b51ac3c08969e277f21b35a60b48fc47669978" + "07775510db8ed040293d9ac69f7430dbba7dade63ce982299e04b79d227873d1")
  // 2^3 mod 1000000007 = 8.
  var r = [UInt8](repeating: 0, count: 4)
  #expect(libsec_rsa_public([0x3B, 0x9A, 0xCA, 0x07], 4, [3], 1, [0, 0, 0, 2], 4, &r) == 0)
  #expect(r == [0, 0, 0, 8])
}
