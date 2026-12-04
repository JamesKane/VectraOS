// SPDX-License-Identifier: BSD-3-Clause

// The sample set's picture pre-processing (vx npu, vx-npu(1)): the baseline JPEG decoder against pictures another
// decoder decoded (Pillow; the pictures' pixels at six points each), the resampling's coefficients, and the
// tensor's size, order and quantisation.

import Foundation
import Testing

@testable import NPUSamples

private func bytes(_ hex: String) -> [UInt8] {
  var out: [UInt8] = []
  var chars = hex.utf8.makeIterator()
  func nibble(_ c: UInt8) -> UInt8 { c <= 0x39 ? c - 0x30 : c - 0x57 }
  while let a = chars.next(), let b = chars.next() { out.append(nibble(a) << 4 | nibble(b)) }
  return out
}

/// (name, width, height, channels, the JPEG as hex, six pixels as (x, y, channel values)), made by Pillow.
private let pictures: [(String, Int, Int, Int, String, [(Int, Int, [Int])])] = [
  (
    "h2v2", 24, 20, 3,
    "ffd8ffe000104a46494600010100000100010000ffdb0043000302020302020303030304030304050805050404050a070706080c0a0c0c0b0a0b0b0d0e12100d0e110e0b0b1016101113141515150c0f171816141812141514ffdb00430103040405040509050509140d0b0d1414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414ffc00011080014001803012200021101031101ffc4001f0000010501010101010100000000000000000102030405060708090a0bffc400b5100002010303020403050504040000017d01020300041105122131410613516107227114328191a1082342b1c11552d1f02433627282090a161718191a25262728292a3435363738393a434445464748494a535455565758595a636465666768696a737475767778797a838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9faffc4001f0100030101010101010101010000000000000102030405060708090a0bffc400b51100020102040403040705040400010277000102031104052131061241510761711322328108144291a1b1c109233352f0156272d10a162434e125f11718191a262728292a35363738393a434445464748494a535455565758595a636465666768696a737475767778797a82838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae2e3e4e5e6e7e8e9eaf2f3f4f5f6f7f8f9faffda000c03010002110311003f00f87bc37f0c7ee7eebf4af55f0d7c31fbbfbafd2bd8bc35f0c47c9fbafd2bd57c35f0c47cbfbafd2b2c26376d4f2b8478e3e1f7cf1ef0dfc31fb9fbafd28afadfc35f0c47c9fbafd28afaba58df7773fae72ae38ff665ef99fe1bf0fd97cbfbbaf55f0d787ec86dfdd51457e59846cff25b846a4fddf799eade1bf0fd97c9fbba28a2beaa937ca7f5d655527f565ef33fffd9",
    [(0, 0, [0, 0, 0]), (23, 0, [246, 4, 138]), (0, 19, [11, 247, 119]), (23, 19, [255, 253, 255]), (12, 10, [134, 132, 135]), (8, 11, [88, 147, 115])]
  ),
  (
    "h1v1", 16, 16, 3,
    "ffd8ffe000104a46494600010100000100010000ffdb0043000302020302020303030304030304050805050404050a070706080c0a0c0c0b0a0b0b0d0e12100d0e110e0b0b1016101113141515150c0f171816141812141514ffdb00430103040405040509050509140d0b0d1414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414ffc00011080010001003011100021101031101ffc4001f0000010501010101010100000000000000000102030405060708090a0bffc400b5100002010303020403050504040000017d01020300041105122131410613516107227114328191a1082342b1c11552d1f02433627282090a161718191a25262728292a3435363738393a434445464748494a535455565758595a636465666768696a737475767778797a838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9faffc4001f0100030101010101010101010000000000000102030405060708090a0bffc400b51100020102040403040705040400010277000102031104052131061241510761711322328108144291a1b1c109233352f0156272d10a162434e125f11718191a262728292a35363738393a434445464748494a535455565758595a636465666768696a737475767778797a82838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae2e3e4e5e6e7e8e9eaf2f3f4f5f6f7f8f9faffda000c03010002110311003f00f923c11f06ff00d5fee3f4a28d60e1be24f87de3e81f03fc1cc797fb8fd2bdda358fea7e1be24f87de3da7c0ff00073fd5fee3f4af84a358ff002cb86f893e1f78fa07c11f06ff00d5fee3f4af7a8d63fa9b86f893e1f78fffd9",
    [(0, 0, [0, 0, 0]), (15, 0, [255, 1, 126]), (0, 15, [0, 254, 129]), (15, 15, [255, 255, 255]), (8, 8, [136, 136, 136]), (5, 9, [86, 153, 120])]
  ),
  (
    "h2v1", 20, 12, 3,
    "ffd8ffe000104a46494600010100000100010000ffdb0043000302020302020303030304030304050805050404050a070706080c0a0c0c0b0a0b0b0d0e12100d0e110e0b0b1016101113141515150c0f171816141812141514ffdb00430103040405040509050509140d0b0d1414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414ffc0001108000c001403012100021101031101ffc4001f0000010501010101010100000000000000000102030405060708090a0bffc400b5100002010303020403050504040000017d01020300041105122131410613516107227114328191a1082342b1c11552d1f02433627282090a161718191a25262728292a3435363738393a434445464748494a535455565758595a636465666768696a737475767778797a838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9faffc4001f0100030101010101010101010000000000000102030405060708090a0bffc400b51100020102040403040705040400010277000102031104052131061241510761711322328108144291a1b1c109233352f0156272d10a162434e125f11718191a262728292a35363738393a434445464748494a535455565758595a636465666768696a737475767778797a82838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae2e3e4e5e6e7e8e9eaf2f3f4f5f6f7f8f9faffda000c03010002110311003f00f97fc25fb3d7dcff0046ff00c76bdabc25fb3d9f93fd1bff001dae8cb730db53d7e08e2ff83de3d6b4cfd9e8fd913fd17f4a2beee38fd16a7f59d1e2ff00ddc7dee87a1f84bc13a4fc9fe8f5ed5e12f04e93f27fa3d7e0d96d79e9a9fe48f0466789f73de3d6b4df04e93f644ff47fd68afbb8d69d96a7f59d1ccf13ece3ef743fffd9",
    [(0, 0, [3, 0, 4]), (19, 0, [247, 4, 158]), (0, 11, [5, 250, 95]), (19, 11, [250, 255, 250]), (10, 6, [131, 141, 133]), (6, 7, [83, 161, 111])]
  ),
  (
    "gray", 16, 8, 1,
    "ffd8ffe000104a46494600010100000100010000ffdb0043000302020302020303030304030304050805050404050a070706080c0a0c0c0b0a0b0b0d0e12100d0e110e0b0b1016101113141515150c0f171816141812141514ffc0000b080008001001011100ffc4001f0000010501010101010100000000000000000102030405060708090a0bffc400b5100002010303020403050504040000017d01020300041105122131410613516107227114328191a1082342b1c11552d1f02433627282090a161718191a25262728292a3435363738393a434445464748494a535455565758595a636465666768696a737475767778797a838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9faffda0008010100003f00f39f02fec61feaff00d07ff1cafa23c0bfb187fabff41ffc72bfffd9",
    [(0, 0, [0]), (15, 0, [95]), (0, 7, [159]), (15, 7, [254]), (8, 4, [143]), (5, 5, [145])]
  ),
]

@Test func theDecoderAgreesWithAnotherDecodersPixelsToWithinTwoLevels() throws {
  for (name, width, height, channels, hex, points) in pictures {
    let image = try Jpeg.decode(bytes(hex))
    #expect(image.width == width && image.height == height && image.channels == channels, "\(name)")
    for (x, y, values) in points {
      for (c, v) in values.enumerated() {
        let got = Int(image.pixels[(y * width + x) * channels + c])
        #expect(abs(got - v) <= 2, "\(name) at \(x),\(y) channel \(c): \(got), expected \(v)")
      }
    }
  }
}

@Test func filesThatAreNotBaselineOrNotJPEGAreRefused() {
  #expect(throws: JpegError.self) { try Jpeg.decode([1, 2, 3, 4, 5, 6]) }
  var progressive = bytes(pictures[0].4)
  // The frame header's marker, SOF0 (ffc0), turned into SOF2.
  if let i = (0..<progressive.count - 1).first(where: { progressive[$0] == 0xFF && progressive[$0 + 1] == 0xC0 }) { progressive[i + 1] = 0xC2 }
  #expect(throws: JpegError.self) { try Jpeg.decode(progressive) }
  let cut = Array(bytes(pictures[0].4).prefix(200))
  #expect(throws: JpegError.self) { try Jpeg.decode(cut) }
}

@Test func theResamplingWeightsOfEachOutputSampleAreOneInFixedPoint() {
  for (a, b) in [(500, 256), (346, 256), (256, 256), (100, 300)] {
    for entry in Preprocess.coefficients(a, b) {
      let sum = entry.weights.reduce(0) { $0 + Int($1) }
      #expect(abs(sum - (1 << 22)) <= entry.weights.count, "\(a) to \(b)")
      #expect(entry.start >= 0 && entry.start + entry.weights.count <= a)
    }
  }
}

@Test func resizingAFlatPictureLeavesItFlatAndItsSizeIsAsAsked() {
  let flat = JpegImage(width: 40, height: 30, channels: 3, pixels: [UInt8](repeating: 77, count: 40 * 30 * 3))
  let smaller = Preprocess.resize(flat, width: 20, height: 15)
  #expect(smaller.width == 20 && smaller.height == 15 && smaller.pixels.allSatisfy { $0 == 77 })
  let bigger = Preprocess.resize(flat, width: 64, height: 48)
  #expect(bigger.pixels.count == 64 * 48 * 3 && bigger.pixels.allSatisfy { $0 == 77 })
  #expect(Preprocess.resize(flat, width: 40, height: 30) == flat)
}

@Test func theTensorIsChannelMajorAndQuantisedAsTheEngineQuantises() throws {
  let jpeg = bytes(pictures[0].4)
  let s8 = try Preprocess.imagenet(jpeg, size: 8, scale: 48.359306, zeroPoint: 0, dataType: 3)
  #expect(s8.count == 3 * 8 * 8)
  let u8 = try Preprocess.imagenet(jpeg, size: 8, scale: 48.359306, zeroPoint: 0, dataType: 2)
  #expect(u8.count == 3 * 8 * 8)
  // Red rises from the picture's left edge to its right: along a row of the first plane.
  let red = s8[0..<64].map { Int(Int8(bitPattern: $0)) }
  #expect(red[7] > red[0] && red[63] > red[56])
  // The mean is subtracted: some values are negative as signed bytes.
  #expect(s8.contains { $0 > 127 } && s8.contains { $0 < 127 })
  #expect(throws: JpegError.self) { try Preprocess.imagenet(jpeg, size: 8, scale: 1, zeroPoint: 0, dataType: 6) }
}

private func sampleBytes(_ name: String) -> [UInt8]? {
  var url = URL(fileURLWithPath: #filePath)
  for _ in 0..<4 { url.deleteLastPathComponent() }
  url.appendPathComponent(".cache/firmware/npu/" + name)
  return (try? Data(contentsOf: url)).map { [UInt8]($0) }
}

@Test(.enabled(if: sampleBytes("ILSVRC2012_val_00002899.JPEG") != nil, "the picture is not in .cache/firmware/npu (vx firmware fetch --download npu-samples)"))
func theSamplePictureDecodesAndMakesTheModelsInput() throws {
  let picture = sampleBytes("ILSVRC2012_val_00002899.JPEG")!
  let image = try Jpeg.decode(picture)
  #expect(image.width == 500 && image.height == 346 && image.channels == 3)
  let tensor = try Preprocess.imagenet(picture, scale: 48.359306, zeroPoint: 0, dataType: 3)
  #expect(tensor.count == 150_528)
}
