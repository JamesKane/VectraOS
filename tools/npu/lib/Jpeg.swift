// SPDX-License-Identifier: BSD-3-Clause

// A baseline JPEG decoder for the host (ITU T.81, JFIF; 8-bit samples, sequential Huffman, one to three components,
// restart intervals): enough to turn the ImageNet pictures of the NPU's sample set into pixels without a library.
// Written from the standard. Progressive, arithmetic-coded and 12-bit files are refused. The upsampling of the chroma
// planes, the conversion to RGB and the 8x8 inverse DCT follow the standard's definitions (the DCT in double
// precision), so pixels differ from another decoder's by the last bit now and then.

public struct JpegError: Error, Equatable, CustomStringConvertible, Sendable {
  public let description: String
  init(_ description: String) { self.description = description }
}

/// Decoded pixels: `channels` (1 or 3) interleaved bytes a pixel, rows from the top.
public struct JpegImage: Equatable, Sendable {
  public var width: Int
  public var height: Int
  public var channels: Int
  public var pixels: [UInt8]
}

private struct HuffmanTable {
  var minCode = [Int](repeating: 0, count: 17)
  var maxCode = [Int](repeating: -1, count: 18)
  var valuePointer = [Int](repeating: 0, count: 17)
  var values: [UInt8] = []

  init() {}

  init(counts: [Int], values: [UInt8]) {
    self.values = values
    var code = 0
    var k = 0
    for length in 1...16 {
      valuePointer[length] = k
      minCode[length] = code
      code += counts[length - 1]
      k += counts[length - 1]
      maxCode[length] = counts[length - 1] == 0 ? -1 : code - 1
      code <<= 1
    }
  }
}

private struct Component {
  var id = 0
  var h = 1
  var v = 1
  var quantTable = 0
  var dcTable = 0
  var acTable = 0
  var blocksWide = 0
  var blocksHigh = 0
  var samples: [UInt8] = []
  var width: Int { blocksWide * 8 }
  var predictor = 0
}

private let zigzag: [Int] = [
  0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43,
  36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
]

private struct BitReader {
  let data: [UInt8]
  var position: Int
  var bits = 0
  var count = 0
  var marker: UInt8?

  init(_ data: [UInt8], at position: Int) {
    self.data = data
    self.position = position
  }

  mutating func bit() throws(JpegError) -> Int {
    if count == 0 {
      guard position < data.count else { throw JpegError("the scan ends early") }
      var byte = data[position]
      position += 1
      if byte == 0xFF {
        guard position < data.count else { throw JpegError("the scan ends early") }
        let next = data[position]
        if next == 0 {
          position += 1
        } else {
          // A marker inside the entropy-coded data: the rest of the scan reads zero bits.
          marker = next
          position -= 1
          byte = 0
        }
      }
      bits = Int(byte)
      count = 8
    }
    count -= 1
    return (bits >> count) & 1
  }

  mutating func receive(_ n: Int) throws(JpegError) -> Int {
    var v = 0
    for _ in 0..<n { v = (v << 1) | (try bit()) }
    return v
  }

  mutating func decode(_ table: HuffmanTable) throws(JpegError) -> Int {
    var code = 0
    for length in 1...16 {
      code = (code << 1) | (try bit())
      if table.maxCode[length] >= 0, code <= table.maxCode[length], code >= table.minCode[length] {
        let index = table.valuePointer[length] + code - table.minCode[length]
        guard index < table.values.count else { throw JpegError("a Huffman code has no symbol") }
        return Int(table.values[index])
      }
    }
    throw JpegError("a Huffman code is longer than 16 bits")
  }

  /// Aligns to a byte and takes a restart marker.
  mutating func restart() throws(JpegError) {
    count = 0
    marker = nil
    while position + 1 < data.count {
      if data[position] == 0xFF, data[position + 1] >= 0xD0, data[position + 1] <= 0xD7 {
        position += 2
        return
      }
      position += 1
    }
    throw JpegError("a restart marker is missing")
  }
}

private func extend(_ v: Int, _ t: Int) -> Int { t == 0 ? 0 : (v < (1 << (t - 1)) ? v - (1 << t) + 1 : v) }

/// cos((2x + 1) u pi / 16) c(u) / 2, for the inverse transform.
private let idctBasis: [Double] = {
  var table = [Double](repeating: 0, count: 64)
  for x in 0..<8 {
    for u in 0..<8 {
      let c = u == 0 ? 0.5 / 2.0.squareRoot() : 0.5
      table[x * 8 + u] = c * cosine(Double((2 * x + 1) * u) * Double.pi / 16)
    }
  }
  return table
}()

/// A cosine by its series, for arguments in [0, 2 pi]: the host's libm is not assumed.
private func cosine(_ x: Double) -> Double {
  var a = x
  while a > Double.pi { a -= 2 * Double.pi }
  while a < -Double.pi { a += 2 * Double.pi }
  var term = 1.0
  var sum = 1.0
  for n in 1..<20 {
    term *= -a * a / Double((2 * n - 1) * (2 * n))
    sum += term
  }
  return sum
}

private func idct(_ coefficients: [Int], into out: inout [UInt8], at origin: Int, stride: Int) {
  var tmp = [Double](repeating: 0, count: 64)
  // Rows, then columns: out(x, y) = sum_u sum_v basis(x, u) basis(y, v) F(v, u).
  for v in 0..<8 {
    for x in 0..<8 {
      var s = 0.0
      for u in 0..<8 { s += idctBasis[x * 8 + u] * Double(coefficients[v * 8 + u]) }
      tmp[v * 8 + x] = s
    }
  }
  for x in 0..<8 {
    for y in 0..<8 {
      var s = 0.0
      for v in 0..<8 { s += idctBasis[y * 8 + v] * tmp[v * 8 + x] }
      let r = Int((s + 128).rounded(.toNearestOrAwayFromZero))
      out[origin + y * stride + x] = UInt8(max(0, min(255, r)))
    }
  }
}

public enum Jpeg {
  public static func decode(_ data: [UInt8]) throws(JpegError) -> JpegImage {
    guard data.count > 4, data[0] == 0xFF, data[1] == 0xD8 else { throw JpegError("not a JPEG file") }
    var p = 2
    var quant = [[Int]](repeating: [Int](repeating: 1, count: 64), count: 4)
    var dc = [HuffmanTable](repeating: HuffmanTable(), count: 4)
    var ac = [HuffmanTable](repeating: HuffmanTable(), count: 4)
    var components: [Component] = []
    var width = 0
    var height = 0
    var restartInterval = 0
    var maxH = 1
    var maxV = 1

    func u16(_ at: Int) throws(JpegError) -> Int {
      guard at + 2 <= data.count else { throw JpegError("a segment runs past the file") }
      return Int(data[at]) << 8 | Int(data[at + 1])
    }

    while p + 4 <= data.count {
      guard data[p] == 0xFF else { throw JpegError("a marker is missing at \(p)") }
      let marker = data[p + 1]
      if marker == 0xFF { p += 1; continue }
      if marker == 0xD8 || (marker >= 0xD0 && marker <= 0xD7) || marker == 0x01 || marker == 0 { p += 2; continue }
      if marker == 0xD9 { break }
      let length = try u16(p + 2)
      let body = p + 4
      let end = p + 2 + length
      guard length >= 2, end <= data.count else { throw JpegError("a segment runs past the file") }
      switch marker {
      case 0xDB:
        var q = body
        while q < end {
          let precision = Int(data[q] >> 4)
          let id = Int(data[q] & 15)
          q += 1
          guard id < 4, precision <= 1, q + 64 * (precision + 1) <= end else { throw JpegError("a quantisation table is invalid") }
          for i in 0..<64 {
            quant[id][zigzag[i]] = precision == 0 ? Int(data[q + i]) : Int(data[q + 2 * i]) << 8 | Int(data[q + 2 * i + 1])
          }
          q += 64 * (precision + 1)
        }
      case 0xC4:
        var q = body
        while q + 17 <= end {
          let tc = Int(data[q] >> 4)
          let id = Int(data[q] & 15)
          var counts: [Int] = []
          var total = 0
          for i in 0..<16 {
            counts.append(Int(data[q + 1 + i]))
            total += counts[i]
          }
          q += 17
          guard id < 4, tc < 2, q + total <= end else { throw JpegError("a Huffman table is invalid") }
          let table = HuffmanTable(counts: counts, values: Array(data[q..<(q + total)]))
          if tc == 0 { dc[id] = table } else { ac[id] = table }
          q += total
        }
      case 0xC0, 0xC1:
        guard length >= 8 else { throw JpegError("the frame header is short") }
        guard data[body] == 8 else { throw JpegError("only 8-bit samples are read") }
        height = try u16(body + 1)
        width = try u16(body + 3)
        let n = Int(data[body + 5])
        guard width > 0, height > 0, n == 1 || n == 3, body + 6 + 3 * n <= end else { throw JpegError("the frame is not 1 or 3 components") }
        components = []
        for i in 0..<n {
          var c = Component()
          c.id = Int(data[body + 6 + 3 * i])
          c.h = Int(data[body + 7 + 3 * i] >> 4)
          c.v = Int(data[body + 7 + 3 * i] & 15)
          c.quantTable = Int(data[body + 8 + 3 * i])
          guard c.h >= 1, c.h <= 4, c.v >= 1, c.v <= 4, c.quantTable < 4 else { throw JpegError("a sampling factor is invalid") }
          maxH = max(maxH, c.h)
          maxV = max(maxV, c.v)
          components.append(c)
        }
      case 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF:
        throw JpegError("only baseline sequential Huffman JPEG is read")
      case 0xDD:
        restartInterval = try u16(body)
      case 0xDA:
        guard !components.isEmpty else { throw JpegError("a scan before the frame") }
        let n = Int(data[body])
        guard n == components.count, body + 1 + 2 * n + 3 <= end else { throw JpegError("a scan that is not of every component is not read") }
        for i in 0..<n {
          let id = Int(data[body + 1 + 2 * i])
          guard let k = components.firstIndex(where: { $0.id == id }) else { throw JpegError("a scan names a component not in the frame") }
          components[k].dcTable = Int(data[body + 2 + 2 * i] >> 4)
          components[k].acTable = Int(data[body + 2 + 2 * i] & 15)
          guard components[k].dcTable < 4, components[k].acTable < 4 else { throw JpegError("a scan names a Huffman table beyond 3") }
        }
        return try scan(
          data, at: end, width: width, height: height, components: &components, maxH: maxH, maxV: maxV, quant: quant, dc: dc, ac: ac,
          restartInterval: restartInterval)
      default:
        break
      }
      p = end
    }
    throw JpegError("no scan in the file")
  }

  private static func scan(
    _ data: [UInt8], at start: Int, width: Int, height: Int, components: inout [Component], maxH: Int, maxV: Int, quant: [[Int]],
    dc: [HuffmanTable], ac: [HuffmanTable], restartInterval: Int
  ) throws(JpegError) -> JpegImage {
    let mcuWide = (width + 8 * maxH - 1) / (8 * maxH)
    let mcuHigh = (height + 8 * maxV - 1) / (8 * maxV)
    for i in 0..<components.count {
      components[i].blocksWide = mcuWide * components[i].h
      components[i].blocksHigh = mcuHigh * components[i].v
      components[i].samples = [UInt8](repeating: 0, count: components[i].blocksWide * 8 * components[i].blocksHigh * 8)
    }
    var reader = BitReader(data, at: start)
    var coefficients = [Int](repeating: 0, count: 64)
    var sinceRestart = 0
    for my in 0..<mcuHigh {
      for mx in 0..<mcuWide {
        if restartInterval > 0, sinceRestart == restartInterval {
          try reader.restart()
          for i in 0..<components.count { components[i].predictor = 0 }
          sinceRestart = 0
        }
        sinceRestart += 1
        for ci in 0..<components.count {
          let h = components[ci].h
          let v = components[ci].v
          for by in 0..<v {
            for bx in 0..<h {
              for i in 0..<64 { coefficients[i] = 0 }
              let t = try reader.decode(dc[components[ci].dcTable])
              guard t <= 11 else { throw JpegError("a DC size is beyond 11") }
              let diff = extend(try reader.receive(t), t)
              components[ci].predictor += diff
              coefficients[0] = components[ci].predictor * quant[components[ci].quantTable][0]
              var k = 1
              while k < 64 {
                let rs = try reader.decode(ac[components[ci].acTable])
                let s = rs & 15
                let r = rs >> 4
                if s == 0 {
                  if r == 15 { k += 16; continue }
                  break
                }
                k += r
                guard k < 64 else { throw JpegError("an AC run goes past the block") }
                let value = extend(try reader.receive(s), s)
                coefficients[zigzag[k]] = value * quant[components[ci].quantTable][zigzag[k]]
                k += 1
              }
              let row = (my * v + by) * 8
              let column = (mx * h + bx) * 8
              idct(coefficients, into: &components[ci].samples, at: row * components[ci].width + column, stride: components[ci].width)
            }
          }
        }
      }
    }

    // Upsample every component to the frame's size, then convert.
    var planes: [[UInt8]] = []
    for c in components {
      planes.append(upsample(c, maxH: maxH, maxV: maxV, width: width, height: height))
    }
    var out = [UInt8](repeating: 0, count: width * height * components.count)
    if components.count == 1 {
      out = planes[0]
    } else {
      for i in 0..<(width * height) {
        let y = Int(planes[0][i])
        let cb = Int(planes[1][i]) - 128
        let cr = Int(planes[2][i]) - 128
        let r = y + ((91881 * cr + 32768) >> 16)
        let g = y + ((-22554 * cb - 46802 * cr + 32768) >> 16)
        let b = y + ((116130 * cb + 32768) >> 16)
        out[3 * i] = UInt8(max(0, min(255, r)))
        out[3 * i + 1] = UInt8(max(0, min(255, g)))
        out[3 * i + 2] = UInt8(max(0, min(255, b)))
      }
    }
    return JpegImage(width: width, height: height, channels: components.count, pixels: out)
  }

  /// The component's samples at the frame's resolution: the triangle filter for halved dimensions (2:1 across, or
  /// across and down), replication otherwise.
  private static func upsample(_ c: Component, maxH: Int, maxV: Int, width: Int, height: Int) -> [UInt8] {
    let stride = c.width
    var out = [UInt8](repeating: 0, count: width * height)
    let xs = maxH / c.h
    let ys = maxV / c.v
    // The component's own size in samples.
    let cw = (width * c.h + maxH - 1) / maxH
    let ch = (height * c.v + maxV - 1) / maxV
    func s(_ x: Int, _ y: Int) -> Int { Int(c.samples[y * stride + x]) }
    if xs == 1 && ys == 1 {
      for y in 0..<height { for x in 0..<width { out[y * width + x] = c.samples[y * stride + x] } }
    } else if xs == 2 && ys == 1 {
      for y in 0..<height {
        for x in 0..<width {
          let i = x / 2
          let near = s(i, y)
          let other = x % 2 == 0 ? (i > 0 ? s(i - 1, y) : near) : (i + 1 < cw ? s(i + 1, y) : near)
          out[y * width + x] = (i == 0 && x == 0) || (i == cw - 1 && x % 2 == 1) ? UInt8(near) : UInt8((3 * near + other + (x % 2 == 0 ? 1 : 2)) >> 2)
        }
      }
    } else if xs == 2 && ys == 2 {
      for y in 0..<height {
        let i = y / 2
        let nearRow = i
        let farRow = y % 2 == 0 ? max(i - 1, 0) : min(i + 1, ch - 1)
        func sum(_ x: Int) -> Int { 3 * s(x, nearRow) + s(x, farRow) }
        for x in 0..<width {
          let k = x / 2
          let this = sum(k)
          if x % 2 == 0 {
            let last = k > 0 ? sum(k - 1) : this
            out[y * width + x] = UInt8((k > 0 ? 3 * this + last + 8 : 4 * this + 8) >> 4)
          } else {
            let next = k + 1 < cw ? sum(k + 1) : this
            out[y * width + x] = UInt8((k + 1 < cw ? 3 * this + next + 7 : 4 * this + 7) >> 4)
          }
        }
      }
    } else {
      for y in 0..<height { for x in 0..<width { out[y * width + x] = c.samples[(y / ys) * stride + x / xs] } }
    }
    return out
  }
}
