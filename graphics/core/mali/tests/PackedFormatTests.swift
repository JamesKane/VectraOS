// SPDX-License-Identifier: BSD-3-Clause

// The 16-bit packed colour formats on the Mali backend (valhall 05 sections 5.2.2.1 and 5.3): what the device says of each, the texel
// format each names, the bytes a clear writes and the bytes the `blit` kernel stores, each field judged against Vulkan's own layout
// of the format (the first channel in the name is the most significant field), written out here by hand.

import GPUCore
import MaliCore
import MaliFakeTransport
import Testing

@testable import GPUCoreMali

private func readBack(_ m: GPUMemory, _ count: Int) -> [UInt8] {
  (0..<count).map { m.pointer!.load(fromByteOffset: $0, as: UInt8.self) }
}

/// The words of the three probe colours in each format: (red 1, alpha 1), (green 1) and (blue 1), the other channels 0, as the
/// Vulkan name lays the fields out.
private let probes: [(format: PixelFormat, red: UInt16, green: UInt16, blue: UInt16)] = [
  // R5G6B5: R [15:11], G [10:5], B [4:0]. Alpha is not stored.
  (.r5g6b5, 0xF800, 0x07E0, 0x001F),
  (.b5g6r5, 0x001F, 0x07E0, 0xF800),
  // R4G4B4A4: R [15:12], G [11:8], B [7:4], A [3:0]; the red probe has alpha 1, the others 0.
  (.r4g4b4a4, 0xF00F, 0x0F00, 0x00F0),
  (.b4g4r4a4, 0x00FF, 0x0F00, 0xF000),
  (.a4r4g4b4, 0xFF00, 0x00F0, 0x000F),
  (.a4b4g4r4, 0xF00F, 0x00F0, 0x0F00),
  // R5G5B5A1: R [15:11], G [10:6], B [5:1], A [0].
  (.r5g5b5a1, 0xF801, 0x07C0, 0x003E),
  (.b5g5r5a1, 0x003F, 0x07C0, 0xF800),
  // A1R5G5B5: A [15], R [14:10], G [9:5], B [4:0].
  (.a1r5g5b5, 0xFC00, 0x03E0, 0x001F),
  (.a1b5g5r5, 0x801F, 0x03E0, 0x7C00),
]

@Suite struct MaliPackedFormats {
  @Test func eightAreSampledDrawnIntoAndBlendedAndTwoAreTransferOnly() throws {
    let (gpu, _, _) = try kernelDevice()
    let limits = gpu.baseLimits
    for f in [PixelFormat.r5g6b5, .b5g6r5, .r4g4b4a4, .b4g4r4a4, .a4r4g4b4, .a4b4g4r4, .a1r5g5b5, .a1b5g5r5] {
      let c = limits.formats(f)
      #expect(c.sampled && c.filterable && c.renderTarget && c.blendable && c.blitSource && c.blitDestination, "\(f)")
      #expect(!c.storage && c.renderSamples == .one && c.sampledSamples == .one, "\(f)")
    }
    // The two whose alpha is the least significant bit: listed (a copy, a fill or a clear of them is the bytes) with no other use.
    for f in [PixelFormat.r5g5b5a1, .b5g5r5a1] {
      var listed = false
      for e in limits.formatTable where e.format == f { listed = true }
      #expect(listed, "\(f)")
      #expect(limits.formats(f) == FormatCapabilities(), "\(f)")
    }
  }

  @Test func eachFormatNamesTheTexelFormatOfItsFieldsOrder() {
    // 05 section 5.2.2.1: index 64 with red in the low bits is RGB1 (Vulkan's B5G6R5), blue in the low bits BGR1; index 65 RGBA
    // and BGRA; index 186 RGBA (A4B4G4R4), BGRA (A4R4G4B4), ARGB (B4G4R4A4) and ABGR (R4G4B4A4).
    func texel(_ f: PixelFormat) -> (Int, Int) {
      let t = f.texelFormat(aspect: .color)!
      return (Int(t.index), Int(t.order))
    }
    #expect(texel(.b5g6r5) == (64, 16) && texel(.r5g6b5) == (64, 20))
    #expect(texel(.a1b5g5r5) == (65, 0) && texel(.a1r5g5b5) == (65, 4))
    #expect(texel(.a4b4g4r4) == (186, 0) && texel(.a4r4g4b4) == (186, 4))
    #expect(texel(.b4g4r4a4) == (186, 8) && texel(.r4g4b4a4) == (186, 12))
    for f in PixelFormat.all where f.texelBlock.bytes == 2 && f.numericType == .unorm && f.aspects == .color && f != .rg8 {
      #expect(f.texelFormat(aspect: .color)!.bytesPerTexel == 2, "\(f)")
    }
  }

  @Test func theTargetsOfEightAreTheirFormatsAndTheOthersAreNone() {
    #expect(PixelFormat.r5g6b5.colourFormat == .packed(PackedColour(shape: .rgb565, stored: [2, 1, 0])))
    #expect(PixelFormat.a4b4g4r4.colourFormat == .packed(PackedColour(shape: .rgba4444, stored: [0, 1, 2, 3])))
    #expect(PixelFormat.r5g5b5a1.packedColour == nil && PixelFormat.b5g5r5a1.packedColour == nil)
    #expect(PixelFormat.rgba8.packedColour == nil)
  }

  @Test func theImagesRefuseWhatTheHardwareHasNoPairingFor() throws {
    let (gpu, _, _) = try kernelDevice()
    for f in [PixelFormat.r5g6b5, .b5g6r5, .r4g4b4a4, .b4g4r4a4, .a4r4g4b4, .a4b4g4r4, .a1r5g5b5, .a1b5g5r5] {
      _ = try gpu.makeImage(ImageDescriptor(format: f, width: 8, height: 8, usage: .renderTarget | .sampled | .copySource))
    }
    for f in [PixelFormat.r5g5b5a1, .b5g5r5a1] {
      #expect(throws: GPUError.self) { try gpu.makeImage(ImageDescriptor(format: f, width: 8, height: 8, usage: .sampled)) }
      #expect(throws: GPUError.self) { try gpu.makeImage(ImageDescriptor(format: f, width: 8, height: 8, usage: .renderTarget)) }
      _ = try gpu.makeImage(ImageDescriptor(format: f, width: 8, height: 8, usage: .copySource | .copyDestination))
    }
  }

  @Test func aClearWritesEachFormatsFieldsWhereVulkanNamesThem() throws {
    let (gpu, _, _) = try kernelDevice()
    let usage: ImageUsage = .copySource | .copyDestination
    for p in probes {
      let image = try gpu.makeImage(ImageDescriptor(format: p.format, width: 4, height: 2, usage: usage))
      let out = try gpu.allocate(.readback, bytes: 16)
      var list = GPUCommandList()
      list.clear(image, color: .float(0, 1, 0, 0))
      list.copy(image, to: out, regions: [BufferImageRegion(imageExtent: Extent3D(width: 4, height: 2))])
      try gpu.run(list, signal: gpu.rule.lastSignalled + 1)
      let got = readBack(out, 16)
      for texel in 0..<8 {
        let value = UInt16(got[texel * 2]) | UInt16(got[texel * 2 + 1]) << 8
        #expect(value == p.green, "\(p.format) texel \(texel): \(value) vs \(p.green)")
      }
    }
  }

  @Test func theTexelOfAClearIsEachFormatsFieldsWhereVulkanNamesThem() {
    // The one texel a clear's kernel repeats, made on the CPU from the value (Transfers.swift's `clearTexel`).
    for p in probes {
      for (n, colour) in [ClearColor.float(1, 0, 0, 1), .float(0, 1, 0, 0), .float(0, 0, 1, 0)].enumerated() {
        let texel = MaliDevice.clearTexel(p.format, 2, colour)
        let value = UInt16(texel[0]) | UInt16(texel[1]) << 8
        #expect(value == [p.red, p.green, p.blue][n], "\(p.format) probe \(n): \(value)")
      }
    }
  }

  @Test func theTexelOfAClearOfFourSixteenBitChannelsIsTheirNormalizedOrScaledIntegers() {
    func words(_ f: PixelFormat, _ c: ClearColor) -> [UInt16] {
      let t = MaliDevice.clearTexel(f, 8, c)
      return (0..<4).map { UInt16(t[2 * $0]) | UInt16(t[2 * $0 + 1]) << 8 }
    }
    #expect(words(.rgba16unorm, .float(1, 0, 0.25, 0.75)) == [65535, 0, 16384, 49151])
    // Snorm rounds a half away from zero: 0.5 * 32767 is 16383.5.
    #expect(words(.rgba16snorm, .float(1, -1, 0.5, -0.5)) == [32767, 0x8001, 16384, 0xC000])
    #expect(words(.rgba16uscaled, .float(1, 1000, 65535, 0)) == [1, 1000, 65535, 0])
    #expect(words(.rgba16sscaled, .float(-1, 1000, -32768, 32767)) == [0xFFFF, 1000, 0x8000, 32767])
    for (f, index) in [(PixelFormat.rgba16unorm, 188), (.rgba16snorm, 124)] {
      let t = f.texelFormat(aspect: .color)!
      #expect(Int(t.index) == index && t.order == 0 && t.bytesPerTexel == 8, "\(f)")
    }
  }

  @Test func theBlitKernelStoresEachFormatsFieldsFromTheTextureUnitsFloats() throws {
    let (gpu, _, runner) = try kernelDevice()
    let usage: ImageUsage = .copySource | .copyDestination
    let source = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 3, height: 1, usage: usage))
    // The three probes' colours: (1, 0, 0, 1), (0, 1, 0, 0) and (0, 0, 1, 0).
    let texels: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 0, 0, 0, 255, 0]
    runner.textures[0] = unormTexture(texels, width: 3, height: 1)
    let up = try gpu.allocate(.upload, bytes: 16)
    for (i, b) in texels.enumerated() { up.pointer!.storeBytes(of: b, toByteOffset: i, as: UInt8.self) }
    // One format of each order of the 565, 4444 (the two with alpha first and last) and 5551 families: each blit is a kernel's compile.
    for p in probes where [PixelFormat.r5g6b5, .r4g4b4a4, .b4g4r4a4, .a1r5g5b5].contains(p.format) {
      let image = try gpu.makeImage(ImageDescriptor(format: p.format, width: 3, height: 1, usage: usage))
      let out = try gpu.allocate(.readback, bytes: 8)
      var list = GPUCommandList()
      list.copy(up, to: source)
      list.blitImage(source, to: image, regions: [ImageBlitRegion(srcMax: Offset3D(x: 3, y: 1, z: 1), dstMax: Offset3D(x: 3, y: 1, z: 1))],
                     filter: .nearest)
      list.copy(image, to: out)
      try gpu.run(list, signal: gpu.rule.lastSignalled + 1)
      let got = readBack(out, 6)
      var words: [UInt16] = []
      for t in 0..<3 { words.append(UInt16(got[t * 2]) | UInt16(got[t * 2 + 1]) << 8) }
      #expect(words == [p.red, p.green, p.blue], "\(p.format): \(words)")
    }
    #expect(runner.ran.filter { $0.kernel == .blit }.count == 4)
  }

  @Test func theCodecDecodesWhatItEncodesToTheFormatsOwnPrecision() {
    for p in probes {
      let raw = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 16)
      defer { raw.deallocate() }
      for v in [[Float(1), 0, 0, 1], [0, 1, 0, 0], [0, 0, 1, 0], [0.25, 0.5, 0.75, 1]] {
        TexelCodec.encode(p.format, v, to: raw)
        let back = TexelCodec.decode(p.format, UnsafeRawPointer(raw))
        // One least significant bit of the field is the format's own step.
        let k = TexelCodec.packed16(p.format)!
        for c in 0..<4 {
          let step = k.widths[c] == 0 ? 1 : 1 / Float((1 << k.widths[c]) - 1)
          let want = k.widths[c] == 0 ? 1 : v[c]
          #expect(abs(back[c] - want) <= step, "\(p.format) channel \(c): \(back[c]) vs \(want)")
        }
      }
    }
  }
}
