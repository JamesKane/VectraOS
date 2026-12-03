// SPDX-License-Identifier: BSD-3-Clause

// The writer of I_PCM streams (drivers/video/h264), checked against a reader written here from the standard's
// syntax: the units, the parameter sets' fields, the slice header and each macroblock's samples, so a stream that
// the board's decoder takes or refuses is known to say what the test means it to.

import Testing

@testable import VideoH264

/// A reader of an RBSP's bits.
struct BitReader {
  let bytes: [UInt8]
  var position = 0

  init(_ bytes: [UInt8]) { self.bytes = bytes }

  mutating func bit() -> Int {
    let b = Int(bytes[position / 8] >> UInt8(7 - position % 8) & 1)
    position += 1
    return b
  }

  mutating func bits(_ n: Int) -> Int {
    var v = 0
    for _ in 0..<n { v = v << 1 | bit() }
    return v
  }

  mutating func ue() -> Int {
    var zeros = 0
    while bit() == 0 { zeros += 1 }
    return (1 << zeros) - 1 + bits(zeros)
  }

  mutating func se() -> Int {
    let k = ue()
    return k % 2 == 1 ? (k + 1) / 2 : -(k / 2)
  }

  mutating func align() { position = (position + 7) / 8 * 8 }
}

/// A stream's NAL units: (header byte, RBSP with the emulation prevention removed).
func units(_ s: [UInt8]) -> [(UInt8, [UInt8])] {
  var out: [(UInt8, [UInt8])] = []
  var starts: [Int] = []
  var i = 0
  while i + 3 < s.count {
    if s[i] == 0 && s[i + 1] == 0 && s[i + 2] == 0 && s[i + 3] == 1 {
      starts.append(i + 4)
      i += 4
    } else {
      i += 1
    }
  }
  for (k, start) in starts.enumerated() {
    let end = k + 1 < starts.count ? starts[k + 1] - 4 : s.count
    var rbsp: [UInt8] = []
    var zeros = 0
    for b in s[(start + 1)..<end] {
      if zeros >= 2 && b == 3 {
        zeros = 0
        continue
      }
      rbsp.append(b)
      zeros = b == 0 ? zeros + 1 : 0
    }
    out.append((s[start], rbsp))
  }
  return out
}

@Test func expGolombCodesAreTheStandards() {
  var w = PCMStream.BitWriter()
  for v: UInt32 in [0, 1, 2, 3, 7, 8, 25, 255] { w.ue(v) }
  w.se(0)
  w.se(1)
  w.se(-1)
  w.se(-3)
  w.trailing()
  var r = BitReader(w.bytes)
  for v in [0, 1, 2, 3, 7, 8, 25, 255] { #expect(r.ue() == v) }
  for v in [0, 1, -1, -3] { #expect(r.se() == v) }
  #expect(r.bit() == 1)
}

@Test func theParameterSetsSayBaselineAndThePicturesSize() throws {
  let sets = try #require(PCMStream.parameterSets(width: 160, height: 144))
  let u = units(sets)
  #expect(u.count == 2)
  #expect(u[0].0 == 0x67 && u[1].0 == 0x68)
  var r = BitReader(u[0].1)
  #expect(r.bits(8) == 66 && r.bits(8) == 0 && r.bits(8) == 20)
  #expect(r.ue() == 0 && r.ue() == 0 && r.ue() == 2 && r.ue() == 1)
  #expect(r.bit() == 0)
  #expect(r.ue() == 9 && r.ue() == 8)
  #expect(r.bit() == 1 && r.bit() == 1 && r.bit() == 0 && r.bit() == 0)
  #expect(r.bit() == 1)  // the stop bit follows the fields
  var p = BitReader(u[1].1)
  #expect(p.ue() == 0 && p.ue() == 0 && p.bit() == 0 && p.bit() == 0 && p.ue() == 0 && p.ue() == 0 && p.ue() == 0)
  #expect(p.bit() == 0 && p.bits(2) == 0 && p.se() == 0 && p.se() == 0 && p.se() == 0)
  #expect(p.bit() == 1 && p.bit() == 0 && p.bit() == 0)
}

@Test func aSizeThatIsNotWholeMacroblocksHasNoStream() {
  #expect(PCMStream.parameterSets(width: 100, height: 144) == nil)
  #expect(PCMStream.picture(width: 160, height: 150, frame: 0) == nil)
  #expect(PCMStream.picture(width: 0, height: 16, frame: 0) == nil)
}

@Test func aPictureIsAnIDRSliceWhoseMacroblocksAreTheFramesSamples() throws {
  let width = 48, height = 32
  for frame in [0, 1, 6] {
    let pic = try #require(PCMStream.picture(width: width, height: height, frame: frame))
    let u = units(pic)
    #expect(u.count == 1 && u[0].0 == 0x65)
    var r = BitReader(u[0].1)
    #expect(r.ue() == 0 && r.ue() == 7 && r.ue() == 0 && r.bits(4) == 0)
    #expect(r.ue() == frame & 1)
    #expect(r.bit() == 0 && r.bit() == 0 && r.se() == 0 && r.ue() == 1)
    var luma = [UInt8](repeating: 0, count: width * height)
    var cb = [UInt8](repeating: 0, count: width * height / 4)
    var cr = [UInt8](repeating: 0, count: width * height / 4)
    for my in 0..<height / 16 {
      for mx in 0..<width / 16 {
        #expect(r.ue() == 25)
        r.align()
        for y in 0..<16 { for x in 0..<16 { luma[(my * 16 + y) * width + mx * 16 + x] = UInt8(r.bits(8)) } }
        for y in 0..<8 { for x in 0..<8 { cb[(my * 8 + y) * (width / 2) + mx * 8 + x] = UInt8(r.bits(8)) } }
        for y in 0..<8 { for x in 0..<8 { cr[(my * 8 + y) * (width / 2) + mx * 8 + x] = UInt8(r.bits(8)) } }
      }
    }
    #expect(r.bit() == 1)  // the trailing bits
    var nv12 = luma
    for i in 0..<cb.count {
      nv12.append(cb[i])
      nv12.append(cr[i])
    }
    #expect(nv12 == PCMStream.nv12(width: width, height: height, frame: frame))
  }
}

@Test func theFirstAccessUnitCarriesTheParameterSetsAndNoOtherDoes() throws {
  let first = try #require(PCMStream.accessUnit(width: 64, height: 64, frame: 0))
  let second = try #require(PCMStream.accessUnit(width: 64, height: 64, frame: 1))
  #expect(units(first).map { $0.0 } == [0x67, 0x68, 0x65])
  #expect(units(second).map { $0.0 } == [0x65])
}

@Test func noSampleIsUnder16SoNoPCMByteIsZero() {
  for frame in 0..<40 {
    for y in stride(from: 0, to: 144, by: 7) {
      for x in stride(from: 0, to: 160, by: 5) {
        #expect(PCMStream.luma(frame: frame, x: x, y: y) >= 16 && PCMStream.luma(frame: frame, x: x, y: y) <= 235)
        #expect(PCMStream.cb(frame: frame, x: x, y: y) >= 16)
        #expect(PCMStream.cr(frame: frame, x: x, y: y) >= 16)
      }
    }
  }
}

@Test func emulationPreventionIsInsertedAfterTwoZerosAndRemovedAgain() {
  let rbsp: [UInt8] = [1, 0, 0, 1, 0, 0, 0, 0, 3, 0, 0, 5, 0, 0]
  let n = PCMStream.nal(reference: 3, type: 5, rbsp: rbsp)
  #expect(n == [0, 0, 0, 1, 0x65, 1, 0, 0, 3, 1, 0, 0, 3, 0, 0, 3, 3, 0, 0, 5, 0, 0])
  #expect(units(n)[0].1 == rbsp)
}

@Test func distinctFramesHaveDistinctPixels() {
  #expect(PCMStream.nv12(width: 64, height: 64, frame: 0) != PCMStream.nv12(width: 64, height: 64, frame: 1))
  #expect(PCMStream.nv12(width: 64, height: 64, frame: 0).count == 64 * 64 * 3 / 2)
}
