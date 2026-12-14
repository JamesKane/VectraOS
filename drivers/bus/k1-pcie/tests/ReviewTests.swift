// SPDX-License-Identifier: BSD-3-Clause

// Review checks (docs/review.md, drivers/bus): what a function's BARs can
// report.

import K1Pcie
import Testing

@Test func theLastBARRegisterIsNeverTwoRegisters() {
  // Type bits say 64-bit, but BAR 5 has no register after it: it is no BAR,
  // or its address's upper half would be written to 0x28.
  #expect(SizedBAR(index: 5, original: 0x4, mask: 0xFFFF_C004) == nil)
}

@Test func aBARLargerThanTheAddressSpaceDoesNotTrapPlacement() async {
  // A 64-bit BAR whose upper half reads 0 with all ones written.
  await #expect(processExitsWith: .success) {
    if let b = SizedBAR(index: 0, original: 0x4, mask: 0xC000_0004, upperMask: 0) {
      _ = Placement.place([b], in: (0x9000_0000, 0x9EFF_FFFF))
    }
  }
}
