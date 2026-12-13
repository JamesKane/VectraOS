// SPDX-License-Identifier: BSD-3-Clause

// The header rules docs/wire-format.md states, which a receiver must hold
// to: the error flag is for replies only, and an event's transaction id is 0.

import IPCWire
import Testing

/// A header's 16 bytes.
func headerBytes(txid: UInt32, kind: UInt8, flags: UInt16) -> [UInt8] {
  var bytes = [UInt8](repeating: 0, count: 16)
  for i in 0..<4 { bytes[i] = UInt8(truncatingIfNeeded: txid >> (8 * UInt32(i))) }
  bytes[4] = kind
  bytes[5] = 1
  bytes[6] = UInt8(truncatingIfNeeded: flags)
  bytes[7] = UInt8(truncatingIfNeeded: flags >> 8)
  return bytes
}

func accepts(_ bytes: [UInt8]) -> Bool { (try? MessageHeader(from: bytes.span.bytes)) != nil }

@Test func theErrorFlagIsForRepliesOnly() {
  #expect(accepts(headerBytes(txid: 0x8000_0001, kind: 2, flags: HeaderFlags.error)))
  #expect(!accepts(headerBytes(txid: 0x8000_0001, kind: 1, flags: HeaderFlags.error)), "a request with the error flag")
  #expect(!accepts(headerBytes(txid: 0, kind: 1, flags: HeaderFlags.error)), "a one-way request with the error flag")
  #expect(!accepts(headerBytes(txid: 0, kind: 3, flags: HeaderFlags.error)), "an event with the error flag")
}

@Test func anEventHasTransactionIdZero() {
  #expect(accepts(headerBytes(txid: 0, kind: 3, flags: 0)))
  #expect(!accepts(headerBytes(txid: 0x8000_0001, kind: 3, flags: 0)), "an event with a transaction id")
}
