// SPDX-License-Identifier: BSD-3-Clause

// HKDF-SHA-256 (crypto/lib/HKDF.swift): RFC 5869's test cases 1 and 3
// (and the long-input case 2 against libsec), and 9front's libsec on
// random salts, inputs and lengths. TODHCHAI_CRYPTO_CASES=N runs N random
// cases instead of 300.

import LibsecOracle
import TDCrypto
import Testing

@Test func hkdfMatchesRFC5869() {
  let ikm = [UInt8](repeating: 0x0b, count: 22)
  let salt = (0...12).map { UInt8($0) }, info = (0xf0...0xf9).map { UInt8($0) }
  let prk = HKDFSHA256.extract(salt: salt, ikm: ikm)
  #expect(hex(prk) == "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5")
  #expect(hex(HKDFSHA256.expand(prk: prk, info: info, length: 42))
          == "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
  // Case 3: no salt, no info.
  let prk3 = HKDFSHA256.extract(salt: [], ikm: ikm)
  #expect(hex(prk3) == "19ef24a32c717b167f33a91d6f648bdf96596776afdb6377ac434c1c293ccb04")
  #expect(hex(HKDFSHA256.derive(salt: [], ikm: ikm, info: [], length: 42))
          == "8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")
  #expect(HKDFSHA256.expand(prk: prk, info: info, length: 0).isEmpty)
}

@Test func hkdfSameAsLibsecOnRandomInputs() {
  var g = Generator(state: 0x484B_4446)
  // RFC 5869's case 2 (80-byte inputs, 82 bytes out) first: libsec's answer is the RFC's.
  let ikm2 = (0...0x4f).map { UInt8($0) }, salt2 = (0x60...0xaf).map { UInt8($0) }, info2 = (0xb0...0xff).map { UInt8($0) }
  var out2 = [UInt8](repeating: 0, count: 82)
  #expect(libsec_hkdf_sha256(salt2, salt2.count, info2, info2.count, ikm2, ikm2.count, &out2, 82) == 0)
  #expect(hex(out2) == "b11e398dc80327a1c8e7f78c596a49344f012eda2d4efad8a050cc4c19afa97c59045a99cac7827271cb41c65e590e09da3275600c2f09b8367793a9aca3db71cc30c58179ec3e87c14c01d5c1f3434f1d87")
  #expect(HKDFSHA256.derive(salt: salt2, ikm: ikm2, info: info2, length: 82) == out2)
  for i in 0..<randomCases {
    let salt = bytes(Int.random(in: 1...80, using: &g), &g), ikm = bytes(Int.random(in: 1...100, using: &g), &g)
    let info = bytes(Int.random(in: 0...60, using: &g), &g)
    let length = Int.random(in: 1...(i % 10 == 0 ? 8000 : 100), using: &g)
    var out = [UInt8](repeating: 0, count: length)
    #expect(libsec_hkdf_sha256(salt, salt.count, info, info.count, ikm, ikm.count, &out, length) == 0)
    #expect(HKDFSHA256.derive(salt: salt, ikm: ikm, info: info, length: length) == out, "HKDF, case \(i)")
  }
}
