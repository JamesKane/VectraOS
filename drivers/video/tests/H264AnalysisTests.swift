// SPDX-License-Identifier: BSD-3-Clause

// The analysis of an encoder's stream (drivers/video/h264/Analysis.swift): the NAL units split at their start codes,
// the sequence parameter set's profile, level and size (with cropping and a High profile's extra fields), a slice's
// kind, and the PSNR by integers against values worked out by hand.

import Testing

@testable import VideoStreams

@Test func theUnitsOfTheWritersStreamAreFoundWithTheirTypes() throws {
  let stream = try #require(PCMStream.accessUnit(width: 160, height: 144, frame: 0))
  let units = H264Analysis.split(stream)
  #expect(units.map { $0.type } == [7, 8, 5])
  #expect(units.map { $0.referenceIDC } == [3, 3, 3])
  #expect(units.allSatisfy { $0.longStartCode })
}

@Test func aThreeByteStartCodeAndAnEmulationPreventionByteAreRead() {
  // 00 00 01 | 41 (type 1, idc 2) 00 00 03 01 | 00 00 00 01 | 68
  let stream: [UInt8] = [0, 0, 1, 0x41, 0, 0, 3, 1, 0, 0, 0, 1, 0x68, 0xCE]
  let units = H264Analysis.split(stream)
  #expect(units.count == 2)
  #expect(units[0].type == 1 && units[0].referenceIDC == 2 && !units[0].longStartCode)
  #expect(units[0].rbsp == [0, 0, 1])
  #expect(units[0].size == 5)
  #expect(units[1].type == 8 && units[1].longStartCode && units[1].rbsp == [0xCE])
}

@Test func aStreamWithNoStartCodeHasNoUnits() {
  #expect(H264Analysis.split([1, 2, 3, 4, 5]).isEmpty)
  #expect(H264Analysis.split([]).isEmpty)
}

@Test func theSPSOfTheWritersStreamIsBaselineLevel2OfTheGivenSize() throws {
  let sets = try #require(PCMStream.parameterSets(width: 160, height: 144))
  let units = H264Analysis.split(sets)
  let sps = try #require(H264Analysis.parseSPS(units[0].rbsp))
  #expect(sps.profile == 66 && sps.constraints == 0 && sps.level == 20 && sps.id == 0)
  #expect(sps.chromaFormat == 1 && sps.referenceFrames == 1)
  #expect(sps.macroblocksAcross == 10 && sps.macroblocksDown == 9 && sps.frameMBsOnly)
  #expect(sps.width == 160 && sps.height == 144)
}

@Test func aHighProfileSPSWithCroppingGivesTheVisibleSize() throws {
  var w = PCMStream.BitWriter()
  w.bits(100, 8)
  w.bits(0, 8)
  w.bits(40, 8)
  w.ue(0)  // seq_parameter_set_id
  w.ue(1)  // chroma_format_idc
  w.ue(0)
  w.ue(0)  // bit depths
  w.bit(0)  // qpprime_y_zero_transform_bypass_flag
  w.bit(0)  // seq_scaling_matrix_present_flag
  w.ue(0)  // log2_max_frame_num_minus4
  w.ue(1)  // pic_order_cnt_type 1
  w.bit(0)
  w.se(0)
  w.se(0)
  w.ue(2)  // two cycle offsets
  w.se(3)
  w.se(-1)
  w.ue(4)  // max_num_ref_frames
  w.bit(0)
  w.ue(119)  // 1920
  w.ue(67)  // 1088
  w.bit(1)  // frame_mbs_only_flag
  w.bit(1)  // direct_8x8_inference_flag
  w.bit(1)  // frame_cropping_flag
  w.ue(0)
  w.ue(0)
  w.ue(0)
  w.ue(4)  // bottom: 4 * 2 rows
  w.bit(0)  // vui
  w.trailing()
  let sps = try #require(H264Analysis.parseSPS(w.bytes))
  #expect(sps.profile == 100 && sps.level == 40 && sps.referenceFrames == 4)
  #expect(sps.width == 1920 && sps.height == 1080)
  #expect(sps.macroblocksAcross == 120 && sps.macroblocksDown == 68)
}

@Test func aTruncatedSPSIsRefused() throws {
  let sets = try #require(PCMStream.parameterSets(width: 160, height: 144))
  let units = H264Analysis.split(sets)
  #expect(H264Analysis.parseSPS(Array(units[0].rbsp.prefix(5))) == nil)
  #expect(H264Analysis.parseSPS([]) == nil)
}

@Test func theSliceKindIsReadFromTheHeader() throws {
  let idr = try #require(PCMStream.accessUnit(width: 64, height: 64, frame: 0))
  let units = H264Analysis.split(idr)
  #expect(H264Analysis.sliceKind(units[0]) == nil)
  #expect(H264Analysis.sliceKind(units[2]) == 2)
  let coded = try #require(PCMStream.codedFrames("IS", width: 64, height: 64))
  let skipped = try #require(PCMStream.accessUnit(width: 64, height: 64, coded: coded[1], first: false))
  let p = H264Analysis.split(skipped)
  #expect(p.count == 1 && p[0].type == 1 && H264Analysis.sliceKind(p[0]) == 0)
}

@Test func theErrorOfEqualPicturesIsZeroAndOfOneStepIsItsSquare() {
  #expect(H264Analysis.squaredError([1, 2, 3], [1, 2, 3]) == 0)
  #expect(H264Analysis.squaredError([10, 20, 30], [13, 16, 30]) == 9 + 16)
  #expect(H264Analysis.psnrTenthsOfDB(squaredError: 0, samples: 100) == nil)
  #expect(H264Analysis.psnrAtLeast(squaredError: 0, samples: 100, tenthsOfDB: 1000))
}

@Test func thePSNRIsTenLogTenOfThePeakSquaredOverTheMeanSquareError() {
  // MSE 1 over 1000 samples: 10 log10 65025 = 48.13 dB.
  #expect(H264Analysis.psnrTenthsOfDB(squaredError: 1000, samples: 1000) == 481)
  // MSE 10: 38.13 dB. MSE 100: 28.13 dB.
  #expect(H264Analysis.psnrTenthsOfDB(squaredError: 10_000, samples: 1000) == 381)
  #expect(H264Analysis.psnrTenthsOfDB(squaredError: 100_000, samples: 1000) == 281)
  // MSE 65.025: 30.0 dB exactly: an error of 65025 over 1000 samples.
  #expect(H264Analysis.psnrTenthsOfDB(squaredError: 65_025, samples: 1000) == 300)
  // A little more error is under 30 dB.
  #expect(H264Analysis.psnrTenthsOfDB(squaredError: 65_100, samples: 1000) == 299)
  // MSE 255^2: 0 dB; and more is reported as 0.
  #expect(H264Analysis.psnrTenthsOfDB(squaredError: 65_025 * 1000, samples: 1000) == 0)
  #expect(H264Analysis.psnrTenthsOfDB(squaredError: 65_025 * 3000, samples: 1000) == 0)
}

@Test func theBoundIsMetAtItsValueAndNotBelow() {
  #expect(H264Analysis.psnrAtLeast(squaredError: 65_025, samples: 1000, tenthsOfDB: 300))
  #expect(!H264Analysis.psnrAtLeast(squaredError: 65_100, samples: 1000, tenthsOfDB: 300))
  #expect(H264Analysis.psnrAtLeast(squaredError: 1000, samples: 1000, tenthsOfDB: 400))
}

@Test func aStreamIsCutIntoItsAccessUnitsWhereHeadersAndFirstSlicesBegin() throws {
  let a = try #require(PCMStream.accessUnit(width: 64, height: 64, frame: 0))
  let b = try #require(PCMStream.accessUnit(width: 64, height: 64, frame: 1))
  let c = try #require(PCMStream.accessUnit(width: 64, height: 64, frame: 2))
  let units = H264Analysis.accessUnits(a + b + c)
  #expect(units == [a, b, c])
  // Parameter sets sent again before a picture start its unit.
  let sets = try #require(PCMStream.parameterSets(width: 64, height: 64))
  let again = H264Analysis.accessUnits(a + sets + b)
  #expect(again.count == 2 && again[0] == a && again[1] == sets + b)
  #expect(H264Analysis.accessUnits([]).isEmpty)
}

@Test func theNALsKnowWhereTheyAreInTheStream() throws {
  let a = try #require(PCMStream.accessUnit(width: 64, height: 64, frame: 0))
  let units = H264Analysis.split(a)
  #expect(units[0].start == 0 && units.last?.end == a.count)
  #expect(units[1].start == units[0].end)
}

@Test func theTestPicturesAreFlatThenAGradientThenAMovingBlock() {
  let w = 160, h = 144
  let flat = H264TestPictures.nv12(width: w, height: h, frame: 0)
  #expect(flat.count == w * h * 3 / 2)
  #expect(flat[0..<(w * h)].allSatisfy { $0 == 90 })
  #expect(stride(from: w * h, to: flat.count, by: 2).allSatisfy { flat[$0] == 140 && flat[$0 + 1] == 100 })
  #expect(H264TestPictures.isFlat(0) && H264TestPictures.isFlat(1) && !H264TestPictures.isFlat(2) && !H264TestPictures.isFlat(3))
  let g = H264TestPictures.nv12(width: w, height: h, frame: 2)
  #expect(g[0] == 16 && g[w - 1] == 235 && g[100 * w] == 16)
  #expect(g[w * h] == 64 && g[w * h + 2 * (w / 2 - 1)] == 192)
  #expect(g[w * h + 1] == 192 && g[w * h + (h / 2 - 1) * w + 1] == 64)
  let b3 = H264TestPictures.nv12(width: w, height: h, frame: 3)
  let b4 = H264TestPictures.nv12(width: w, height: h, frame: 4)
  // The block is 32 by 32 at x = 16 in picture 3 and at x = 48 in picture 4, the gradient elsewhere.
  #expect(b3[48 * w + 16] == 235 && b3[79 * w + 47] == 235 && b3[48 * w + 15] == g[48 * w + 15] && b3[48 * w + 48] == g[48 * w + 48])
  #expect(b4[48 * w + 16] == g[48 * w + 16] && b4[48 * w + 48] == 235)
  #expect(b3[w * h + 24 * w + 2 * 8] == 90 && b3[w * h + 24 * w + 2 * 8 + 1] == 240)
}
