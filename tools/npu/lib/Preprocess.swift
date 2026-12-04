// SPDX-License-Identifier: BSD-3-Clause

// The ImageNet pre-processing of the NPU's sample set (the model hub's `imagenet_preprocess_method1`: resize the
// shorter side to size + 32 with a bilinear filter, crop the centre size x size, scale to [0, 1], subtract the mean
// and divide by the deviation of each channel) and the quantisation `EngineInfer.forward` applies before it loads
// the tensor: round(x * scale - zero point), clipped to the type. The result is the input tensor's bytes,
// channel-major (1 x 3 x size x size).
//
// The resize is the resampling of the Pillow imaging library as that library documents it: a triangle filter whose
// support grows with the reduction, coefficients in 22-bit fixed point, a horizontal pass and then a vertical one,
// each rounded to 8 bits. The decode (Jpeg.swift) differs from libjpeg's in the last bit now and then, so a byte of
// the tensor may differ from the reference's by one level; the check that uses it is the top class.

public enum Preprocess {
  private static let precision = 22

  /// The coefficients that resample `inSize` samples to `outSize` (bilinear): for each output sample its first input
  /// sample and its fixed-point weights.
  static func coefficients(_ inSize: Int, _ outSize: Int) -> [(start: Int, weights: [Int32])] {
    let scale = Double(inSize) / Double(outSize)
    let filterScale = max(scale, 1.0)
    let support = 1.0 * filterScale
    var out: [(Int, [Int32])] = []
    for xx in 0..<outSize {
      let center = (Double(xx) + 0.5) * scale
      let inverse = 1.0 / filterScale
      var lo = Int(center - support + 0.5)
      if lo < 0 { lo = 0 }
      var hi = Int(center + support + 0.5)
      if hi > inSize { hi = inSize }
      hi -= lo
      var w = [Double](repeating: 0, count: max(hi, 0))
      var total = 0.0
      for x in 0..<w.count {
        let t = abs((Double(x + lo) - center + 0.5) * inverse)
        w[x] = t < 1.0 ? 1.0 - t : 0.0
        total += w[x]
      }
      var fixed: [Int32] = []
      for x in 0..<w.count {
        let k = total != 0 ? w[x] / total : w[x]
        let scaled = k * Double(1 << precision)
        fixed.append(Int32(k < 0 ? -0.5 + scaled : 0.5 + scaled))
      }
      out.append((lo, fixed))
    }
    return out
  }

  private static func clip(_ v: Int) -> UInt8 { UInt8(max(0, min(255, v))) }

  /// `image` resampled to `width` x `height`.
  public static func resize(_ image: JpegImage, width: Int, height: Int) -> JpegImage {
    guard width != image.width || height != image.height else { return image }
    let c = image.channels
    var current = image
    if width != image.width {
      let k = coefficients(image.width, width)
      var out = [UInt8](repeating: 0, count: width * image.height * c)
      for y in 0..<image.height {
        for x in 0..<width {
          for ch in 0..<c {
            var sum = 1 << (precision - 1)
            for (i, w) in k[x].weights.enumerated() { sum += Int(image.pixels[(y * image.width + k[x].start + i) * c + ch]) * Int(w) }
            out[(y * width + x) * c + ch] = clip(sum >> precision)
          }
        }
      }
      current = JpegImage(width: width, height: image.height, channels: c, pixels: out)
    }
    if height != image.height {
      let k = coefficients(image.height, height)
      var out = [UInt8](repeating: 0, count: width * height * c)
      for y in 0..<height {
        for x in 0..<width {
          for ch in 0..<c {
            var sum = 1 << (precision - 1)
            for (i, w) in k[y].weights.enumerated() { sum += Int(current.pixels[((k[y].start + i) * width + x) * c + ch]) * Int(w) }
            out[(y * width + x) * c + ch] = clip(sum >> precision)
          }
        }
      }
      current = JpegImage(width: width, height: height, channels: c, pixels: out)
    }
    return current
  }

  /// The tensor for `jpeg`: `size` x `size`, quantised for an input of the given scale, zero point and type
  /// (`aipu_data_type_t`: 2 is u8, 3 is s8).
  public static func imagenet(
    _ jpeg: [UInt8], size: Int = 224, scale: Float, zeroPoint: Int32, dataType: UInt32
  ) throws(JpegError) -> [UInt8] {
    guard dataType == 2 || dataType == 3 else { throw JpegError("an input of data type \(dataType) is not made") }
    var image = try Jpeg.decode(jpeg)
    if image.channels == 1 {
      var rgb = [UInt8](repeating: 0, count: image.width * image.height * 3)
      for i in 0..<(image.width * image.height) { for ch in 0..<3 { rgb[3 * i + ch] = image.pixels[i] } }
      image = JpegImage(width: image.width, height: image.height, channels: 3, pixels: rgb)
    }
    // Resize(size + 32): the shorter side to it, the longer in proportion (truncated).
    let target = size + 32
    let shorter = min(image.width, image.height)
    let longer = max(image.width, image.height)
    let newLonger = Int(Double(target) * Double(longer) / Double(shorter))
    let (w, h) = image.width <= image.height ? (target, newLonger) : (newLonger, target)
    image = resize(image, width: w, height: h)
    // CenterCrop: the offsets are rounded half to even.
    let top = Int((Double(image.height - size) / 2.0).rounded(.toNearestOrEven))
    let left = Int((Double(image.width - size) / 2.0).rounded(.toNearestOrEven))
    let mean: [Float] = [0.485, 0.456, 0.406]
    let deviation: [Float] = [0.229, 0.224, 0.225]
    let low: Double = dataType == 3 ? -128 : 0
    let high: Double = dataType == 3 ? 127 : 255
    var out = [UInt8](repeating: 0, count: 3 * size * size)
    for ch in 0..<3 {
      for y in 0..<size {
        for x in 0..<size {
          let pixel = Float(image.pixels[((top + y) * image.width + left + x) * 3 + ch])
          let normalised = (pixel / 255 - mean[ch]) / deviation[ch]
          let q = (Double(normalised) * Double(scale) - Double(zeroPoint)).rounded(.toNearestOrEven)
          let clipped = max(low, min(high, q))
          out[(ch * size + y) * size + x] = dataType == 3 ? UInt8(bitPattern: Int8(clipped)) : UInt8(clipped)
        }
      }
    }
    return out
  }
}
