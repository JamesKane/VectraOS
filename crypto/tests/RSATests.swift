// SPDX-License-Identifier: BSD-3-Clause

// RSA signature verification (crypto/lib/RSA.swift): every Wycheproof
// case of rsa_signature_2048_sha256 (PKCS#1 v1.5: modified padding, wrong
// digest algorithm and parameters, signatures at and past n, truncated and
// extended ones), rsa_pss_2048_sha256_mgf1_32 (PSS with a 32-byte salt),
// and a subset of rsa_signature_4096_sha512 (data/wycheproof); the
// modulus and exponent rules; and 9front's libsec (rsaencrypt over libmp)
// on the raw public operation for random moduli and exponents.
// TODHCHAI_CRYPTO_CASES=N runs N random cases instead of 300.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import LibsecOracle
@testable import TDCrypto
import Testing

struct RSAGroup: Decodable {
  struct Key: Decodable {
    let modulus: String
    let publicExponent: String
  }
  struct Case: Decodable {
    let tcId: Int
    let msg: String
    let sig: String
    let result: String
  }
  let publicKey: Key
  let sha: String
  let tests: [Case]
}

func rsaHash(_ name: String) -> RSAHash {
  switch name {
  case "SHA-256": .sha256
  case "SHA-384": .sha384
  default: .sha512
  }
}

func rsaFile(_ name: String) throws -> [RSAGroup] {
  struct File: Decodable { let testGroups: [RSAGroup] }
  let data = try #require(FileManager.default.contents(atPath: repository + "/data/wycheproof/" + name))
  return try JSONDecoder().decode(File.self, from: data).testGroups
}

@Test func rsaPKCS1PassesWycheproof() throws {
  var valid = 0, invalid = 0
  for file in ["rsa_signature_2048_sha256_test.json", "rsa_signature_4096_sha512_test.json"] {
    for group in try rsaFile(file) {
      let key = try #require(RSAPublicKey(modulus: unhex(group.publicKey.modulus), exponent: unhex(group.publicKey.publicExponent)))
      let hash = rsaHash(group.sha)
      for t in group.tests {
        let ok = key.verifyPKCS1v15(digest: hash.hash(unhex(t.msg)), hash: hash, signature: unhex(t.sig))
        if t.result == "acceptable" { continue }
        #expect(ok == (t.result == "valid"), "\(file) case \(t.tcId)")
        if t.result == "valid" { valid += 1 } else { invalid += 1 }
      }
    }
  }
  #expect(valid == 16 && invalid == 500)
}

@Test func rsaPSSPassesWycheproof() throws {
  var valid = 0, invalid = 0
  for group in try rsaFile("rsa_pss_2048_sha256_mgf1_32_test.json") {
    let key = try #require(RSAPublicKey(modulus: unhex(group.publicKey.modulus), exponent: unhex(group.publicKey.publicExponent)))
    for t in group.tests {
      let digest = SHA256.hash(unhex(t.msg))
      let ok = key.verifyPSS(digest: digest, hash: .sha256, signature: unhex(t.sig), saltLength: 32)
      #expect(ok == (t.result == "valid"), "case \(t.tcId)")
      // The default salt is the digest's length, and this file's is 32.
      #expect(key.verifyPSS(digest: digest, hash: .sha256, signature: unhex(t.sig)) == ok, "default salt, case \(t.tcId)")
      if t.result == "valid" { valid += 1 } else { invalid += 1 }
    }
  }
  #expect(valid == 63 && invalid == 45)
}

@Test func rsaRefusesWeakOrMalformedKeys() throws {
  let group = try rsaFile("rsa_signature_2048_sha256_test.json")[0]
  let n = unhex(group.publicKey.modulus)
  let e = unhex(group.publicKey.publicExponent)
  #expect(RSAPublicKey(modulus: n, exponent: e) != nil)
  #expect(RSAPublicKey(modulus: n, exponent: [1]) == nil)  // e = 1
  #expect(RSAPublicKey(modulus: n, exponent: [4]) == nil)  // even
  #expect(RSAPublicKey(modulus: n, exponent: []) == nil)
  #expect(RSAPublicKey(modulus: n, exponent: [1, 0, 0, 0, 1]) == nil)  // over 32 bits
  var even = n
  even[even.count - 1] &= 0xFE
  #expect(RSAPublicKey(modulus: even, exponent: e) == nil)
  var short = Array(n.prefix(100))
  short[99] |= 1
  #expect(RSAPublicKey(modulus: short, exponent: e) == nil)  // 800 bits
  #expect(RSAPublicKey(modulus: [1] + [UInt8](repeating: 1, count: 600), exponent: e) == nil)  // over 4096
  // A signature of the wrong length, or not below n, or the digest of another hash.
  let key = RSAPublicKey(modulus: n, exponent: e)!
  let t = group.tests[0]
  let digest = SHA256.hash(unhex(t.msg)), sig = unhex(t.sig)
  #expect(key.verifyPKCS1v15(digest: digest, hash: .sha256, signature: sig))
  #expect(!key.verifyPKCS1v15(digest: digest, hash: .sha256, signature: [0] + sig))
  #expect(!key.verifyPKCS1v15(digest: digest, hash: .sha256, signature: Array(sig.dropLast())))
  #expect(!key.verifyPKCS1v15(digest: SHA384.hash(unhex(t.msg)), hash: .sha384, signature: sig))
  #expect(!key.verifyPKCS1v15(digest: Array(digest.dropLast()), hash: .sha256, signature: sig))
}

@Test func rsaPublicOperationSameAsLibsecOnRandomKeys() {
  var g = Generator(state: 0x5253_4150_5542)
  for i in 0..<min(randomCases, 120) {
    let bits = [1024, 1032, 1536, 2048, 2056, 3072, 4096][i % 7]
    var n = bytes(bits / 8, &g)
    n[0] |= 0x80
    n[n.count - 1] |= 1
    let exponents: [[UInt8]] = [[3], [0x11], [1, 0, 1], bytes(4, &g).enumerated().map { $0.offset == 3 ? $0.element | 1 : $0.element }]
    let e = exponents[i % 4]
    var m = bytes(n.count, &g)
    m[0] = 0  // below n, which has its top bit set
    guard let key = RSAPublicKey(modulus: n, exponent: e), e != [0, 0, 0, 1], e.reduce(0, { $0 | Int($1) }) >= 3 else { continue }
    var theirs = [UInt8](repeating: 0, count: n.count)
    #expect(libsec_rsa_public(n, n.count, e, e.count, m, m.count, &theirs) == 0)
    #expect(key.recover(m).map(hex) == hex(theirs), "bits \(bits), case \(i)")
  }
}
