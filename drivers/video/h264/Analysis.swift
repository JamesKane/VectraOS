// SPDX-License-Identifier: BSD-3-Clause

// What a test needs to judge an H.264 stream an encoder made (ITU-T H.264, clauses 7.3 and 7.4, a public document;
// D4: nothing third-party goes on the device): the stream split into its NAL units at the start codes, the
// sequence parameter set's profile, level and picture size, each slice's type, and how close one picture is to
// another (PSNR, by integers, so no floating point is needed).

public enum H264Analysis {
  /// A NAL unit: its type (`nal_unit_type`), its `nal_ref_idc`, and its bytes after the one-byte header with the
  /// emulation prevention bytes removed (the RBSP, with its trailing bits).
  public struct NAL: Equatable, Sendable {
    public var type: Int
    public var referenceIDC: Int
    public var rbsp: [UInt8]
    /// How many bytes the unit took in the stream, start code excluded.
    public var size: Int
    /// The start code was four bytes (`00 00 00 01`) rather than three.
    public var longStartCode: Bool
    /// Where the unit's start code begins in the stream, and where the unit ends (the trailing zero bytes left out).
    public var start: Int
    public var end: Int
  }

  /// The NAL units of an Annex B byte stream, in order. Leading zero bytes before the first start code are skipped;
  /// a stream with no start code has none.
  public static func split(_ stream: [UInt8]) -> [NAL] {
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
    var out: [NAL] = []
    for (k, s) in starts.enumerated() {
      var end = k + 1 < starts.count ? starts[k + 1].code : stream.count
      // Zeros before the next start code are its (long) start code's or trailing zero bytes, not this unit's.
      while end > s.body && stream[end - 1] == 0 { end -= 1 }
      guard end > s.body else { continue }
      let header = stream[s.body]
      guard header & 0x80 == 0 else { continue }
      let long = s.code > 0 && stream[s.code - 1] == 0
      out.append(
        NAL(
          type: Int(header & 0x1F), referenceIDC: Int(header >> 5 & 3), rbsp: unescape(Array(stream[(s.body + 1)..<end])),
          size: end - s.body, longStartCode: long, start: long ? s.code - 1 : s.code, end: end))
    }
    return out
  }

  /// The stream cut into access units (clause 7.4.1.2.3, for streams of one slice or more a picture, no
  /// redundant or auxiliary pictures): a new unit starts at a parameter set, SEI or delimiter that comes after a slice,
  /// and at a slice whose first macroblock is 0 after a slice. Each is the stream's own bytes.
  public static func accessUnits(_ stream: [UInt8]) -> [[UInt8]] {
    let units = split(stream)
    var out: [[UInt8]] = []
    var current: [UInt8] = []
    var hasSlice = false
    for u in units {
      let isSlice = u.type >= 1 && u.type <= 5
      var starts = false
      if hasSlice {
        if (u.type >= 6 && u.type <= 9) || u.type == 14 { starts = true }
        if isSlice {
          var r = Bits(u.rbsp)
          starts = r.ue() == 0
        }
      }
      if starts {
        out.append(current)
        current = []
        hasSlice = false
      }
      current += stream[u.start..<u.end]
      if isSlice { hasSlice = true }
    }
    if !current.isEmpty { out.append(current) }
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

  struct Bits {
    let bytes: [UInt8]
    var position = 0
    var failed = false

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func bit() -> Int {
      guard position < bytes.count * 8 else {
        failed = true
        return 0
      }
      let b = Int(bytes[position >> 3] >> UInt8(7 - position & 7) & 1)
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
      while bit() == 0 && !failed {
        zeros += 1
        if zeros > 31 {
          failed = true
          return 0
        }
      }
      return (1 << zeros) - 1 + bits(zeros)
    }

    mutating func se() -> Int {
      let k = ue()
      return k & 1 == 1 ? (k + 1) / 2 : -(k / 2)
    }
  }

  /// What the sequence parameter set says (clause 7.3.2.1.1).
  public struct SPS: Equatable, Sendable {
    public var profile: Int
    /// `constraint_set0_flag` to `constraint_set5_flag`, bit 0 the first.
    public var constraints: Int
    public var level: Int
    public var id: Int
    public var chromaFormat: Int
    public var referenceFrames: Int
    public var macroblocksAcross: Int
    public var macroblocksDown: Int
    public var frameMBsOnly: Bool
    /// The cropped (visible) size.
    public var width: Int
    public var height: Int
  }

  /// A sequence parameter set's RBSP (a NAL unit of type 7), or nil if it ends early or says what this doesn't read.
  public static func parseSPS(_ rbsp: [UInt8]) -> SPS? {
    var r = Bits(rbsp)
    let profile = r.bits(8)
    let constraints = r.bits(8)
    let level = r.bits(8)
    let id = r.ue()
    var chroma = 1
    if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
      chroma = r.ue()
      if chroma == 3 { _ = r.bit() }
      _ = r.ue()
      _ = r.ue()
      _ = r.bit()
      if r.bit() == 1 {
        let lists = chroma != 3 ? 8 : 12
        for i in 0..<lists where r.bit() == 1 {
          var last = 8, next = 8
          for _ in 0..<(i < 6 ? 16 : 64) {
            if next != 0 {
              next = (last + r.se() + 256) % 256
            }
            last = next == 0 ? last : next
          }
        }
      }
    }
    _ = r.ue()
    let pocType = r.ue()
    if pocType == 0 {
      _ = r.ue()
    } else if pocType == 1 {
      _ = r.bit()
      _ = r.se()
      _ = r.se()
      let n = r.ue()
      guard n <= 255 else { return nil }
      for _ in 0..<n { _ = r.se() }
    }
    let references = r.ue()
    _ = r.bit()
    let across = r.ue() + 1
    let downUnits = r.ue() + 1
    let frameOnly = r.bit() == 1
    if !frameOnly { _ = r.bit() }
    _ = r.bit()
    let down = downUnits * (frameOnly ? 1 : 2)
    var width = across * 16, height = down * 16
    if r.bit() == 1 {
      let left = r.ue(), right = r.ue(), top = r.ue(), bottom = r.ue()
      let unitX = chroma == 1 || chroma == 2 ? 2 : 1
      let unitY = (chroma == 1 ? 2 : 1) * (frameOnly ? 1 : 2)
      width -= unitX * (left + right)
      height -= unitY * (top + bottom)
    }
    guard !r.failed, width > 0, height > 0 else { return nil }
    return SPS(
      profile: profile, constraints: constraints, level: level, id: id, chromaFormat: chroma, referenceFrames: references,
      macroblocksAcross: across, macroblocksDown: down, frameMBsOnly: frameOnly, width: width, height: height)
  }

  /// A slice's `slice_type` reduced to its kind: 0 P, 1 B, 2 I, 3 SP, 4 SI (clause 7.4.3), or nil for a unit that
  /// isn't a slice or ends early.
  public static func sliceKind(_ nal: NAL) -> Int? {
    guard nal.type == 1 || nal.type == 5 else { return nil }
    var r = Bits(nal.rbsp)
    _ = r.ue()
    let t = r.ue()
    guard !r.failed, t < 10 else { return nil }
    return t % 5
  }

  // MARK: Closeness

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
