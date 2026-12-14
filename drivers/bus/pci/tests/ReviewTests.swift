// SPDX-License-Identifier: BSD-3-Clause

// Review checks (docs/review.md, drivers/bus): a BAR whose type bits say
// 64-bit in the header's last BAR register.

import PCI
import Testing

@Test func aSixtyFourBitBARInTheLastRegisterHasNoHugeSize() throws {
  // BAR 5 of a device and BAR 1 of a bridge have no register after them.
  for (header, index) in [(UInt8(0), 5), (UInt8(1), 1)] {
    let model = Model()
    let at = FunctionAddress(bus: 0, device: 1, function: 0)
    model.add(at, vendor: 0x1234, device: 0x5678, classCode: 0x02, subclass: 0, header: header)
    model.bar(at, index, address: 0xE000_0000, size: 0x4000, low: 0x4)
    let f = try #require(probe(model, at))
    #expect(f.bars.allSatisfy { $0.size <= 1 << 32 }, "\(f.bars)")
  }
}
