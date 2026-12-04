// SPDX-License-Identifier: BSD-3-Clause

// The VP9 sample (drivers/video/vpu/native/vp9-lossless.ivf) and its reader (drivers/video/vp9): the container, the
// uncompressed headers of its frames (a key frame's size, and that it codes losslessly, so that a decoder's output is
// the source's pictures), and the pictures it was made from.

import Foundation
import Testing

@testable import VideoStreams

func sampleBytes() -> [UInt8]? {
  // This file is drivers/video/tests/VP9SampleTests.swift; the sample is beside the engine's test program.
  var path = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
  for _ in 0..<2 { path.deleteLastPathComponent() }
  path.appendPathComponent("vpu/native/vp9-lossless.ivf")
  guard let data = try? Data(contentsOf: path) else { return nil }
  return [UInt8](data)
}

@Test func theSampleIsSixVP9FramesOfTheSizeItClaims() throws {
  let bytes = try #require(sampleBytes())
  let file = try #require(IVF.parse(bytes))
  #expect(file.fourCC == Array("VP90".utf8))
  #expect(file.width == VP9Sample.width && file.height == VP9Sample.height)
  #expect(file.frames.count == VP9Sample.pictures)
  // The board's buffers are 64 KiB; every frame fits, and none is a superframe's index alone.
  for f in file.frames { #expect(f.count > 16 && f.count < 60 * 1024) }
  // The sample is small enough to carry in the board images.
  #expect(bytes.count < 32 * 1024)
}

@Test func theSamplesKeyFramesAreLosslessAndTheOthersAreShown() throws {
  let bytes = try #require(sampleBytes())
  let file = try #require(IVF.parse(bytes))
  var keys: [Int] = []
  for (i, f) in file.frames.enumerated() {
    let h = try #require(VP9Header.parse(f), "frame \(i)")
    #expect(h.profile == 0 && !h.showExistingFrame && h.showFrame)
    if h.keyFrame {
      keys.append(i)
      #expect(h.width == 160 && h.height == 144)
      #expect(h.baseQIndex == 0 && h.lossless, "frame \(i) is lossless")
    }
  }
  #expect(keys == [0, 3])
}

@Test func anIVFWithTheWrongCountOrALengthPastTheEndHasNoFrames() {
  var b = [UInt8](repeating: 0, count: 32)
  b.replaceSubrange(0..<4, with: [0x44, 0x4B, 0x49, 0x46])
  b[6] = 32
  b[24] = 1
  #expect(IVF.parse(b) == nil)  // a frame is said and none is there
  b += [3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3]
  #expect(IVF.parse(b)?.frames == [[1, 2, 3]])
  b[32] = 9
  #expect(IVF.parse(b) == nil)
  #expect(IVF.parse([1, 2, 3]) == nil)
}

@Test func theHeaderOfAKeyFrameIsReadFromTheSpecsSyntax() {
  // Hand-made: frame marker 2, profile 0, no existing frame, key, shown, not error resilient, the sync code, color space 2,
  // range 0, size 33 by 17, no render size, refresh context 1, parallel 0, context 0, filter level 10 sharpness 0 deltas
  // off, base_q_idx 0, no deltas.
  var w = StreamBitWriter()
  w.bits(2, 2)
  w.bits(0, 2)
  w.bit(0)
  w.bit(0)
  w.bit(1)
  w.bit(0)
  w.bits(0x498342, 24)
  w.bits(2, 3)
  w.bit(0)
  w.bits(32, 16)
  w.bits(16, 16)
  w.bit(0)
  w.bit(1)
  w.bit(0)
  w.bits(0, 2)
  w.bits(10, 6)
  w.bits(0, 3)
  w.bit(0)
  w.bits(0, 8)
  w.bits(0, 3)
  w.bits(0, 8)
  let h = VP9Header.parse(w.bytes)
  #expect(h?.keyFrame == true && h?.width == 33 && h?.height == 17 && h?.lossless == true)
  // A coded delta makes it lossy.
  var v = StreamBitWriter()
  v.bits(2, 2)
  v.bits(0, 2)
  v.bit(0)
  v.bit(0)
  v.bit(1)
  v.bit(0)
  v.bits(0x498342, 24)
  v.bits(2, 3)
  v.bit(0)
  v.bits(32, 16)
  v.bits(16, 16)
  v.bit(0)
  v.bit(1)
  v.bit(0)
  v.bits(0, 2)
  v.bits(10, 6)
  v.bits(0, 3)
  v.bit(0)
  v.bits(0, 8)
  v.bit(1)
  v.bits(3, 5)
  v.bits(0, 2)
  v.bits(0, 8)
  #expect(VP9Header.parse(v.bytes)?.lossless == false)
  #expect(VP9Header.parse([0x00, 0x00, 0x00]) == nil)
}

@Test func theSamplesPicturesAreWhatTheEncoderWasGiven() {
  let raw = VP9Sample.i420()
  #expect(raw.count == 160 * 144 * 3 / 2 * 6)
  // Picture 0's first luma and chroma samples, from the PCM stream's formulas.
  #expect(raw[0] == PCMStream.luma(frame: 0, x: 0, y: 0))
  #expect(raw[160 * 144] == PCMStream.cb(frame: 0, x: 0, y: 0))
  #expect(raw[160 * 144 + 80 * 72] == PCMStream.cr(frame: 0, x: 0, y: 0))
  // A later one is the encoder test's: frame 2 is the gradient.
  #expect(VP9Sample.nv12(frame: 2) == H264TestPictures.nv12(width: 160, height: 144, frame: 2))
  #expect(VP9Sample.nv12(frame: 0) != VP9Sample.nv12(frame: 1))
}
