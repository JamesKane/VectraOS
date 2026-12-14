// SPDX-License-Identifier: BSD-3-Clause

// Component review checks (docs/review.md): each fails while its finding stands.

import DisplayDevice
import Testing

/// A block with its checksum set.
private func sealed(_ block: [UInt8]) -> [UInt8] {
  var b = block
  b[127] = 0 &- b[0..<127].reduce(0, &+)
  return b
}

private func baseBlock(extensions: UInt8, descriptors: [[UInt8]] = []) -> [UInt8] {
  var b = [UInt8](repeating: 0, count: 128)
  b[0..<8] = [0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0]
  for i in 38..<54 { b[i] = 1 }  // no standard timings
  for (n, d) in descriptors.enumerated() { b[(54 + n * 18)..<(72 + n * 18)] = d[...] }
  b[126] = extensions
  return sealed(b)
}

/// A CTA extension whose data blocks say they end past the block: a monitor's bytes.
@Test func aCTABlockThatOverstatesItsDataDoesNotTrap() async {
  await #expect(processExitsWith: .success) {
    var cta = [UInt8](repeating: 0, count: 128)
    cta[0] = 0x02
    cta[1] = 3
    cta[2] = 0xFF  // detailed timings at 255: past the block's end
    _ = EDID.modes(baseBlock(extensions: 1) + sealed(cta))
  }
}

/// A 1080-line detailed timing, interlaced or not.
private func dtd(clock10kHz: Int, width: Int, height: Int, interlaced: Bool) -> [UInt8] {
  var d = [UInt8](repeating: 0, count: 18)
  d[0] = UInt8(clock10kHz & 0xFF)
  d[1] = UInt8(clock10kHz >> 8)
  d[2] = UInt8(width & 0xFF)
  d[3] = 0x18  // horizontal blanking 280
  d[4] = UInt8((width >> 8) << 4 | 1)
  d[5] = UInt8(height & 0xFF)
  d[6] = 45
  d[7] = UInt8((height >> 8) << 4)
  d[8] = 88
  d[9] = 44
  d[10] = (4 << 4) | 5
  d[17] = 0x18 | (interlaced ? 0x80 : 0)
  return d
}

/// `preferred` (status's) and `modes().first` (the mode set) name the same mode.
@Test func thePreferredModeIsTheFirstOfTheModes() {
  let bytes = baseBlock(extensions: 0, descriptors: [
    dtd(clock10kHz: 7425, width: 1920, height: 540, interlaced: true),
    dtd(clock10kHz: 14850, width: 1920, height: 1080, interlaced: false),
  ])
  let preferred = EDID(bytes)?.preferred
  let first = EDID.modes(bytes).first
  #expect(preferred?.width == first.map { Int($0.hActive) })
  #expect(preferred?.height == first.map { Int($0.vActive) })
}
