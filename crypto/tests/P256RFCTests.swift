// SPDX-License-Identifier: BSD-3-Clause

// P-256's RFC 5903 key pair, the one CryptoSuite checks on the target.

import TDCrypto
import Testing

@Test func p256IsRFC5903s() {
  // §8.1: the initiator's key pair.
  let i = unhex("c88f01f510d9ac3f70a292daa2316de544e9aab8afe84049c62a9c57862d1433")
  #expect(P256.publicKey(privateKey: i).map(hex)
    == "04dad0b65394221cf9b051e1feca5787d098dfe637fc90b9ef945d0c3772581180" + "5271a0461cdb8252d61f1c456fa3e59ab1f45b33accf5f58389e0577b8990bb3")
}
