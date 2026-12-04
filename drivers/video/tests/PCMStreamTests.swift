// SPDX-License-Identifier: BSD-3-Clause

// The writer of I_PCM streams (drivers/video/h264), checked against a reader written here from the standard's
// syntax: the units, the parameter sets' fields, the slice header and each macroblock's samples, so a stream that
// the board's decoder takes or refuses is known to say what the test means it to.

import Testing

@testable import VideoStreams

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

// MARK: Pictures with references

/// A decoder of these streams' slices, written from 7.3.3 to 7.3.5 of the standard: it reads the slice header the
/// writer's parameter sets imply, then the macroblocks (mb_skip_run and mb_type for a P slice), and rebuilds the
/// picture from the reference: a skipped macroblock is a copy of the reference's, an I_PCM one its samples.
struct SliceModel {
  var luma: [UInt8]
  var cb: [UInt8]
  var cr: [UInt8]
  let width: Int
  let height: Int
  var frameNum = 0

  init(width: Int, height: Int) {
    self.width = width
    self.height = height
    luma = [UInt8](repeating: 0, count: width * height)
    cb = [UInt8](repeating: 0, count: width * height / 4)
    cr = cb
  }

  mutating func place(_ r: inout BitReader, _ index: Int) {
    let mx = index % (width / 16), my = index / (width / 16)
    for y in 0..<16 { for x in 0..<16 { luma[(my * 16 + y) * width + mx * 16 + x] = UInt8(r.bits(8)) } }
    for y in 0..<8 { for x in 0..<8 { cb[(my * 8 + y) * (width / 2) + mx * 8 + x] = UInt8(r.bits(8)) } }
    for y in 0..<8 { for x in 0..<8 { cr[(my * 8 + y) * (width / 2) + mx * 8 + x] = UInt8(r.bits(8)) } }
  }

  /// Decodes the NAL unit `unit` (header byte, RBSP) and returns the picture as nv12; nil where the syntax isn't ours.
  mutating func decode(_ unit: (UInt8, [UInt8])) -> [UInt8]? {
    let type = Int(unit.0 & 31)
    guard type == 5 || type == 1, unit.0 >> 5 != 0 else { return nil }
    var r = BitReader(unit.1)
    guard r.ue() == 0 else { return nil }  // first_mb_in_slice
    let sliceType = r.ue()
    guard r.ue() == 0 else { return nil }  // pic_parameter_set_id
    let fn = r.bits(4)
    let total = (width / 16) * (height / 16)
    if type == 5 {
      guard sliceType == 7 || sliceType == 2, fn == 0 else { return nil }
      _ = r.ue()  // idr_pic_id
      guard r.bit() == 0, r.bit() == 0 else { return nil }  // no_output_of_prior_pics, long_term_reference
      frameNum = 0
    } else {
      guard sliceType == 5 || sliceType == 0, fn == (frameNum + 1) % 16 else { return nil }
      guard r.bit() == 0, r.bit() == 0 else { return nil }  // num_ref_idx_active_override, list modification
      guard r.bit() == 0 else { return nil }  // adaptive_ref_pic_marking_mode_flag
      frameNum = fn
    }
    guard r.se() == 0, r.ue() == 1 else { return nil }  // slice_qp_delta, deblocking off
    var index = 0
    if type == 5 {
      while index < total {
        guard r.ue() == 25 else { return nil }
        r.align()
        place(&r, index)
        index += 1
      }
    } else {
      // The skipped macroblocks keep the reference's samples, which are what this model already holds.
      while index < total {
        index += r.ue()  // mb_skip_run
        guard index <= total else { return nil }
        if index == total { break }  // more_rbsp_data() is false after a run that ends the slice
        guard r.ue() == 30 else { return nil }  // I_PCM in a P slice
        r.align()
        place(&r, index)
        index += 1
      }
    }
    guard index == total, r.bit() == 1 else { return nil }  // the trailing bits follow the last macroblock
    var out = luma
    for i in 0..<cb.count {
      out.append(cb[i])
      out.append(cr[i])
    }
    return out
  }
}

@Test func thePatternsNameTheirPictures() throws {
  let f = try #require(PCMStream.codedFrames("ISMIM", width: 48, height: 32))
  #expect(f.map { $0.idr } == [true, false, false, true, false])
  #expect(f.map { $0.frameNum } == [0, 1, 2, 0, 1])
  #expect(f.map { $0.idrID } == [0, 0, 0, 1, 0])
  #expect(f.map { $0.content } == [0, 1, 2, 3, 4])
  #expect(f[1].pcm == [false, false, false, false, false, false])
  #expect(f[2].pcm.filter { $0 }.count == 1)  // (i * 7 + 2) % 5 == 0 holds for i = 4 of 0..<6
  #expect(f[2].pcm[4])
  #expect(PCMStream.codedFrames("PI", width: 48, height: 32) == nil)
  #expect(PCMStream.codedFrames("IX", width: 48, height: 32) == nil)
  #expect(PCMStream.codedFrames("SI", width: 48, height: 32) == nil)
  #expect(PCMStream.codedFrames("I", width: 50, height: 32) == nil)
}

@Test func frameNumbersWrapAtSixteen() throws {
  let f = try #require(PCMStream.codedFrames("I" + String(repeating: "S", count: 17), width: 16, height: 16))
  #expect(f[15].frameNum == 15 && f[16].frameNum == 0 && f[17].frameNum == 1)
}

@Test func aSkippedPictureIsOneRunAndACopyOfTheReference() throws {
  let width = 160, height = 144
  let frames = try #require(PCMStream.codedFrames("IS", width: width, height: height))
  let pic = try #require(PCMStream.picture(width: width, height: height, coded: frames[1]))
  let u = units(pic)
  #expect(u.count == 1 && u[0].0 == 0x61)  // nal_ref_idc 3, type 1
  #expect(pic.count < 20)
  var r = BitReader(u[0].1)
  #expect(r.ue() == 0 && r.ue() == 5 && r.ue() == 0 && r.bits(4) == 1)
  #expect(r.bit() == 0 && r.bit() == 0 && r.bit() == 0 && r.se() == 0 && r.ue() == 1)
  #expect(r.ue() == 90)  // all the macroblocks of a 10 by 9 picture
  #expect(r.bit() == 1)
  let want = PCMStream.expected(width: width, height: height, frames: frames)
  #expect(want[0] == want[1])
  #expect(want[0] == PCMStream.nv12(width: width, height: height, frame: 0))
}

@Test func aMixedPictureHoldsItsPCMMacroblocksAndTheReferencesRest() throws {
  let width = 64, height = 48
  let frames = try #require(PCMStream.codedFrames("IM", width: width, height: height))
  let want = PCMStream.expected(width: width, height: height, frames: frames)
  let first = PCMStream.nv12(width: width, height: height, frame: 0)
  let second = PCMStream.nv12(width: width, height: height, frame: 1)
  // Of the 12 macroblocks, (i * 7 + 1) % 5 == 0 for 2 and 7 only.
  let mask = frames[1].pcm
  #expect(mask.filter { $0 }.count == 2 && mask[2] && mask[7])
  for my in 0..<3 {
    for mx in 0..<4 {
      let from = mask[my * 4 + mx] ? second : first
      for y in 0..<16 {
        let row = (my * 16 + y) * width + mx * 16
        #expect(Array(want[1][row..<(row + 16)]) == Array(from[row..<(row + 16)]))
      }
    }
  }
}

@Test func theSliceModelDecodesEveryStreamTheWriterMakes() throws {
  for (width, height, pattern) in [(160, 144, "ISSMIMSMMS"), (48, 32, "IMMMSSIIMS"), (16, 16, "ISMIS")] {
    let frames = try #require(PCMStream.codedFrames(pattern, width: width, height: height))
    let want = PCMStream.expected(width: width, height: height, frames: frames)
    var model = SliceModel(width: width, height: height)
    for (i, f) in frames.enumerated() {
      let au = try #require(PCMStream.accessUnit(width: width, height: height, coded: f, first: i == 0))
      let u = units(au)
      var kinds: [UInt8] = i == 0 ? [0x67, 0x68] : []
      kinds.append(f.idr ? 0x65 : 0x61)
      #expect(u.map { $0.0 } == kinds)
      let out = model.decode(u[u.count - 1])
      #expect(out == want[i], "picture \(i) of \(pattern) at \(width)x\(height)")
    }
  }
}

@Test func aPCMPictureStillMatchesTheOldWriter() throws {
  let width = 48, height = 32
  let frames = try #require(PCMStream.codedFrames("I", width: width, height: height))
  #expect(PCMStream.picture(width: width, height: height, coded: frames[0]) == PCMStream.picture(width: width, height: height, frame: 0))
  #expect(PCMStream.expected(width: width, height: height, frames: frames)[0] == PCMStream.nv12(width: width, height: height, frame: 0))
}

@Test func aMaskOfTheWrongLengthHasNoPicture() {
  let bad = PCMStream.CodedFrame(idr: false, frameNum: 1, idrID: 0, content: 1, pcm: [true])
  #expect(PCMStream.picture(width: 32, height: 32, coded: bad) == nil)
}
