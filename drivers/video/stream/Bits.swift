// SPDX-License-Identifier: BSD-3-Clause

// What the writers and readers of the codecs' test streams share (D4: nothing third-party goes on the device): bits
// in and out with Exp-Golomb codes, the Annex B byte stream both H.264 and HEVC use (start codes and emulation
// prevention), and how close two pictures are (PSNR, by integers, so no floating point is needed).

/// A writer of an RBSP's bits, most significant first.
public struct StreamBitWriter {
  public var bytes: [UInt8] = []
  var current: UInt8 = 0
  var count = 0

  public init() {}

  public mutating func bit(_ b: Int) {
    current = current << 1 | UInt8(b & 1)
    count += 1
    if count == 8 {
      bytes.append(current)
      current = 0
      count = 0
    }
  }

  public mutating func bits(_ value: UInt32, _ n: Int) {
    var i = n - 1
    while i >= 0 {
      bit(Int(value >> UInt32(i) & 1))
      i -= 1
    }
  }

  /// An unsigned Exp-Golomb code.
  public mutating func ue(_ v: UInt32) {
    let n = UInt64(v) + 1
    var length = 0
    while n >> UInt64(length + 1) != 0 { length += 1 }
    for _ in 0..<length { bit(0) }
    var i = length
    while i >= 0 {
      bit(Int(n >> UInt64(i) & 1))
      i -= 1
    }
  }

  /// A signed Exp-Golomb code.
  public mutating func se(_ v: Int) { ue(v > 0 ? UInt32(2 * v - 1) : UInt32(-2 * v)) }

  /// Whether the next bit starts a byte.
  public var aligned: Bool { count == 0 }

  /// Zero bits to the next byte.
  public mutating func alignZero() { while count != 0 { bit(0) } }

  /// The RBSP trailing bits: a one, then zeros to the byte.
  public mutating func trailing() {
    bit(1)
    alignZero()
  }
}

/// A reader of an RBSP's bits, with Exp-Golomb codes; `failed` says it read past the end.
public struct StreamBitReader {
  public let bytes: [UInt8]
  public var position = 0
  public var failed = false

  public init(_ bytes: [UInt8]) { self.bytes = bytes }

  public mutating func bit() -> Int {
    guard position < bytes.count * 8 else {
      failed = true
      return 0
    }
    let b = Int(bytes[position >> 3] >> UInt8(7 - position & 7) & 1)
    position += 1
    return b
  }

  public mutating func bits(_ n: Int) -> Int {
    var v = 0
    for _ in 0..<n { v = v << 1 | bit() }
    return v
  }

  public mutating func ue() -> Int {
    var zeros = 0
    while bit() == 0 && !failed {
      zeros += 1
      if zeros > 31 {
        failed = true
        return 0
      }
    }
    return (1 << zeros) - 1 + bits(zeros)
  }

  public mutating func se() -> Int {
    let k = ue()
    return k & 1 == 1 ? (k + 1) / 2 : -(k / 2)
  }
}

/// The Annex B byte stream, which H.264 and HEVC both use: NAL units after start codes, with emulation prevention
/// in their payload.
public enum AnnexB {
  /// A unit found in a stream: where its start code begins, where its first header byte is, and where it ends (the
  /// trailing zero bytes left out).
  public struct Span: Equatable, Sendable {
    public var start: Int
    public var body: Int
    public var end: Int
    public var longStartCode: Bool
  }

  /// The units of a stream, in order. Leading zero bytes before the first start code are skipped.
  public static func spans(_ stream: [UInt8]) -> [Span] {
    var starts: [(code: Int, body: Int)] = []
    var i = 0
    while i + 2 < stream.count {
      if stream[i] == 0, stream[i + 1] == 0, stream[i + 2] == 1 {
        starts.append((i, i + 3))
        i += 3
      } else {
        i += 1
      }
    }
    var out: [Span] = []
    for (k, s) in starts.enumerated() {
      var end = k + 1 < starts.count ? starts[k + 1].code : stream.count
      // Zeros before the next start code are its (long) start code's or trailing zero bytes, not this unit's.
      while end > s.body && stream[end - 1] == 0 { end -= 1 }
      guard end > s.body else { continue }
      let long = s.code > 0 && stream[s.code - 1] == 0
      out.append(Span(start: long ? s.code - 1 : s.code, body: s.body, end: end, longStartCode: long))
    }
    return out
  }

  /// A NAL unit: a four-byte start code, the header bytes and the RBSP with emulation prevention (a 3 after two zero
  /// bytes where the next byte is 3 or less).
  public static func unit(header: [UInt8], rbsp: [UInt8]) -> [UInt8] {
    var out: [UInt8] = [0, 0, 0, 1] + header
    var zeros = 0
    for b in rbsp {
      if zeros >= 2 && b <= 3 {
        out.append(3)
        zeros = 0
      }
      out.append(b)
      zeros = b == 0 ? zeros + 1 : 0
    }
    return out
  }

  /// The bytes with each emulation prevention byte (`03` after two zeros) taken out.
  public static func unescape(_ bytes: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var zeros = 0
    for b in bytes {
      if zeros >= 2 && b == 3 {
        zeros = 0
        continue
      }
      out.append(b)
      zeros = b == 0 ? zeros + 1 : 0
    }
    return out
  }
}

/// How close one picture is to another, by integers.
public enum Closeness {
  /// The sum of the squared differences of two sample arrays of the same length.
  public static func squaredError(_ a: [UInt8], _ b: [UInt8]) -> UInt64 {
    precondition(a.count == b.count)
    var sum: UInt64 = 0
    for i in 0..<a.count {
      let d = Int(a[i]) - Int(b[i])
      sum &+= UInt64(d * d)
    }
    return sum
  }

  /// The PSNR of `samples` samples with squared error `sum` against an 8-bit peak (10 log10 (255^2 n / sum)), in tenths
  /// of a decibel, rounded down, by integers. `nil` for no error at all (the pictures are the same); 0 for one under 0 dB.
  public static func psnrTenthsOfDB(squaredError sum: UInt64, samples: Int) -> Int? {
    guard sum > 0, samples > 0 else { return nil }
    let numerator = UInt64(65025) * UInt64(samples)
    guard numerator >= sum else { return 0 }
    var scaled = sum
    var decades = 0
    while scaled <= numerator / 10 {
      scaled *= 10
      decades += 1
    }
    // numerator / scaled is in [1, 10). Find the most m below 100 with scaled * 10^(m/100) <= numerator, the power of
    // ten kept in fixed point (a billionth) and stepped by 10^(1/100).
    var power: UInt64 = 1_000_000_000
    var best = 0
    for m in 0..<100 {
      if scaled * (power / 100_000) <= numerator * 10_000 { best = m } else { break }
      power = power * 1_023_292_992 / 1_000_000_000
    }
    return decades * 100 + best
  }

  /// Whether the PSNR is at least `tenths` tenths of a decibel (pictures with no error always are).
  public static func psnrAtLeast(squaredError sum: UInt64, samples: Int, tenthsOfDB tenths: Int) -> Bool {
    guard let have = psnrTenthsOfDB(squaredError: sum, samples: samples) else { return true }
    return have >= tenths
  }
}
