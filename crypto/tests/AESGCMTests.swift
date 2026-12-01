// SPDX-License-Identifier: BSD-3-Clause

// AES-GCM (crypto/lib/AESGCM.swift): the GCM specification's test cases
// (McGrew and Viega, "The Galois/Counter Mode of Operation", appendix B:
// cases 1, 2, 4 and 16), every Wycheproof case with a 12-byte IV and a
// 128-bit tag (data/wycheproof/aes_gcm_test.json, whole; other IV lengths
// and 192-bit keys are outside what AESGCM takes), and 9front's libsec on
// random keys, nonces and data of both key sizes.
//
// Constant time is by construction, not measured: the cipher is the
// bitsliced core (no secret-indexed table) and GHASH multiplies by masks,
// with no table of the hash key's multiples (libsec's is indexed by the
// data, and is the one part of the oracle that is not constant time).
// TODHCHAI_CRYPTO_CASES=N runs N random cases instead of 300.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import LibsecOracle
import TDCrypto
import Testing

private let gcmKey = "feffe9928665731c6d6a8f9467308308"
private let gcmIV = "cafebabefacedbaddecaf888"
private let gcmPlain = "d9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a721c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b39"
private let gcmAAD = "feedfacedeadbeeffeedfacedeadbeefabaddad2"

@Test func aesGCMMatchesTheSpecificationsCases() {
  func check(_ key: String, _ iv: String, _ aad: String, _ p: String, _ c: String, _ t: String, _ name: String) {
    let g = AESGCM(key: unhex(key))
    let sealed = g.seal(unhex(p), nonce: unhex(iv), aad: unhex(aad))
    #expect(hex(sealed) == c + t, "\(name)")
    #expect(g.open(sealed, nonce: unhex(iv), aad: unhex(aad)).map { hex($0) } == p, "\(name)")
  }
  check(String(repeating: "00", count: 16), String(repeating: "00", count: 12), "", "", "", "58e2fccefa7e3061367f1d57a4e7455a", "case 1")
  check(String(repeating: "00", count: 16), String(repeating: "00", count: 12), "", String(repeating: "00", count: 16),
        "0388dace60b6a392f328c2b971b2fe78", "ab6e47d42cec13bdf53a67b21257bddf", "case 2")
  check(gcmKey, gcmIV, gcmAAD, gcmPlain,
        "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e091",
        "5bc94fbc3221a5db94fae95ae7121a47", "case 4")
  check(gcmKey + gcmKey, gcmIV, gcmAAD, gcmPlain,
        "522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662",
        "76fc6ece0f4e1768cddf8853bb2d551b", "case 16")
}

@Test func aesGCMRefusesWhatIsChanged() {
  let g = AESGCM(key: unhex(gcmKey))
  let sealed = g.seal(unhex(gcmPlain), nonce: unhex(gcmIV), aad: unhex(gcmAAD))
  #expect(g.open(sealed, nonce: unhex(gcmIV), aad: unhex(gcmAAD)) != nil)
  for i in [0, 30, sealed.count - 17, sealed.count - 16, sealed.count - 1] {
    var bad = sealed
    bad[i] ^= 1
    #expect(g.open(bad, nonce: unhex(gcmIV), aad: unhex(gcmAAD)) == nil, "byte \(i)")
  }
  #expect(g.open(sealed, nonce: unhex(gcmIV), aad: unhex(gcmAAD + "00")) == nil)
  #expect(g.open(sealed, nonce: unhex("cafebabefacedbaddecaf889"), aad: unhex(gcmAAD)) == nil)
  #expect(g.open(Array(sealed.dropLast()), nonce: unhex(gcmIV), aad: unhex(gcmAAD)) == nil)
  #expect(g.open([1, 2, 3], nonce: unhex(gcmIV)) == nil && g.open(sealed, nonce: [1, 2]) == nil)
}

private struct GCMCase: Decodable {
  let tcId: Int
  let flags: [String]
  let key: String
  let iv: String
  let aad: String
  let msg: String
  let ct: String
  let tag: String
  let result: String
}

private struct GCMFile: Decodable {
  struct Group: Decodable {
    let ivSize: Int
    let keySize: Int
    let tagSize: Int
    let tests: [GCMCase]
  }
  let testGroups: [Group]
}

@Test func aesGCMPassesWycheproof() throws {
  let data = FileManager.default.contents(atPath: repository + "/data/wycheproof/aes_gcm_test.json")!
  let file = try JSONDecoder().decode(GCMFile.self, from: data)
  var valid = 0, invalid = 0
  for g in file.testGroups where g.ivSize == 96 && g.tagSize == 128 && (g.keySize == 128 || g.keySize == 256) {
    for t in g.tests {
      let gcm = AESGCM(key: unhex(t.key))
      let sealed = unhex(t.ct) + unhex(t.tag)
      let opened = gcm.open(sealed, nonce: unhex(t.iv), aad: unhex(t.aad))
      if t.result == "valid" {
        #expect(opened.map { hex($0) } == t.msg, "open, tcId \(t.tcId)")
        #expect(hex(gcm.seal(unhex(t.msg), nonce: unhex(t.iv), aad: unhex(t.aad))) == t.ct + t.tag, "seal, tcId \(t.tcId)")
        valid += 1
      } else {
        #expect(opened == nil, "tcId \(t.tcId) \(t.flags)")
        invalid += 1
      }
    }
  }
  #expect(valid > 60 && invalid > 20)
}

@Test func libsecsGCMIsTheSpecificationsToo() {
  var out = [UInt8](repeating: 0, count: 60 + 16)
  let p = unhex(gcmPlain), key = unhex(gcmKey), iv = unhex(gcmIV), aad = unhex(gcmAAD)
  #expect(libsec_aes_gcm_seal(key, 16, iv, aad, aad.count, p, p.count, &out) == 0)
  #expect(hex(out) == "42831ec2217774244b7221b784d0d49ce3aa212f2c02a4e035c17e2329aca12e21d514b25466931c7d8f6a5aac84aa051ba30b396a0aac973d58e0915bc94fbc3221a5db94fae95ae7121a47")
}

@Test func aesGCMSameAsLibsecOnRandomInputs() {
  var g = Generator(state: 0x4743_4D)
  for i in 0..<randomCases {
    let keyLength = i % 2 == 0 ? 16 : 32
    let key = bytes(keyLength, &g), nonce = bytes(12, &g)
    // Lengths on and off the 16- and 64-byte boundaries, empty included.
    let n = i % 5 == 0 ? [0, 1, 15, 16, 17, 63, 64, 65, 255, 256, 1000][i / 5 % 11] : Int.random(in: 0...300, using: &g)
    let a = i % 3 == 0 ? 0 : Int.random(in: 0...100, using: &g)
    let plain = bytes(n, &g), aad = bytes(a, &g)
    var sealedByLibsec = [UInt8](repeating: 0, count: n + 16)
    #expect(libsec_aes_gcm_seal(key, keyLength, nonce, aad, a, plain, n, &sealedByLibsec) == 0)
    let gcm = AESGCM(key: key)
    #expect(gcm.seal(plain, nonce: nonce, aad: aad) == sealedByLibsec, "seal, case \(i)")
    #expect(gcm.open(sealedByLibsec, nonce: nonce, aad: aad) == plain, "open, case \(i)")
    var back = [UInt8](repeating: 0, count: n)
    #expect(libsec_aes_gcm_open(key, keyLength, nonce, aad, a, sealedByLibsec, n, &back) == 0 && back == plain)
  }
}
