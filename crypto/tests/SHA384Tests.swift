// SPDX-License-Identifier: BSD-3-Clause

// SHA-384 (crypto/lib/SHA384.swift): FIPS 180-4's examples, the padding's
// boundaries fed in pieces, and 9front's libsec on random inputs.
// TODHCHAI_CRYPTO_CASES=N runs N random cases instead of 300.

import LibsecOracle
import TDCrypto
import Testing

@Test func sha384MatchesFIPS180() {
  #expect(hex(SHA384.hash([])) == "38b060a751ac96384cd9327eb1b1e36a21fdb71114be07434c0cc7bf63f6e1da274edebfe76f65fbd51ad2f14898b95b")
  #expect(hex(SHA384.hash(Array("abc".utf8))) == "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7")
  let long = Array("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu".utf8)
  #expect(hex(SHA384.hash(long)) == "09330c33f71147e83d192fc782cd1b4753111b173b3b05d22fa08086e3b0f712fcc7c71a557e2db966c3e9fa91746039")
  // A million "a" (FIPS 180-2's long example).
  var h = SHA384()
  let a = [UInt8](repeating: 0x61, count: 1000)
  for _ in 0..<1000 { h.update(a) }
  #expect(hex(h.finalize()) == "9d0e1809716474cb086e834e310a4a1ced149e9c00f248527972cec5704c2a5b07b8b3dc38ecc4ebae97ddd87f3d8985")
}

@Test func sha384InPiecesIsWhole() {
  for n in [0, 1, 111, 112, 113, 127, 128, 129, 239, 240, 241, 1000] {
    let bytes = (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
    let whole = SHA384.hash(bytes)
    for piece in [1, 3, 64, 127, 128, 129] {
      var h = SHA384()
      var i = 0
      while i < n {
        h.update(Array(bytes[i..<min(n, i + piece)]))
        i += piece
      }
      #expect(h.finalize() == whole, "\(n) bytes in pieces of \(piece)")
    }
  }
}

@Test func libsecsSHA384IsFIPS180() {
  var out = [UInt8](repeating: 0, count: 48)
  let abc = Array("abc".utf8)
  #expect(libsec_sha384(abc, abc.count, &out) == 0)
  #expect(hex(out) == "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7")
}

@Test func sha384SameAsLibsecOnRandomInputs() {
  var g = Generator(state: 0x5348_4133_3834)
  for i in 0..<randomCases {
    let message = bytes(Int.random(in: 0...(i % 10 == 0 ? 5000 : 300), using: &g), &g)
    var digest = [UInt8](repeating: 0, count: 48)
    #expect(libsec_sha384(message, message.count, &digest) == 0)
    #expect(SHA384.hash(message) == digest, "SHA-384, case \(i)")
  }
}
