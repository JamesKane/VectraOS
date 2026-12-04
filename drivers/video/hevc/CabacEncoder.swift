// SPDX-License-Identifier: BSD-3-Clause

// The arithmetic encoder of H.265's entropy coding (ITU-T H.265, clause 9.3, a public document; D4: nothing
// third-party goes on the device): context-coded bins, terminating bins and the flush that precedes PCM samples
// and ends a slice segment. It writes the bytes of a slice segment's data for a test stream (HEVCPCMStream).

public struct CabacEncoder {
  /// Table 9-52's `rangeTabLps`: the range of the less probable symbol for each state and each quarter of the range.
  static let rangeTabLps: [[UInt8]] = [
    [128, 176, 208, 240], [128, 167, 197, 227], [128, 158, 187, 216], [123, 150, 178, 205], [116, 142, 169, 195],
    [111, 135, 160, 185], [105, 128, 152, 175], [100, 122, 144, 166], [95, 116, 137, 158], [90, 110, 130, 150],
    [85, 104, 123, 142], [81, 99, 117, 135], [77, 94, 111, 128], [73, 89, 105, 122], [69, 85, 100, 116],
    [66, 80, 95, 110], [62, 76, 90, 104], [59, 72, 86, 99], [56, 69, 81, 94], [53, 65, 77, 89], [51, 62, 73, 85],
    [48, 59, 69, 80], [46, 56, 66, 76], [43, 53, 63, 72], [41, 50, 59, 69], [39, 48, 56, 65], [37, 45, 54, 62],
    [35, 43, 51, 59], [33, 41, 48, 56], [32, 39, 46, 53], [30, 37, 43, 50], [29, 35, 41, 48], [27, 33, 39, 45],
    [26, 31, 37, 43], [24, 30, 35, 41], [23, 28, 33, 39], [22, 27, 32, 37], [21, 26, 30, 35], [20, 24, 29, 33],
    [19, 23, 27, 31], [18, 22, 26, 30], [17, 21, 25, 28], [16, 20, 23, 27], [15, 19, 22, 25], [14, 18, 21, 24],
    [14, 17, 20, 23], [13, 16, 19, 22], [12, 15, 18, 21], [12, 14, 17, 20], [11, 14, 16, 19], [11, 13, 15, 18],
    [10, 12, 15, 17], [10, 12, 14, 16], [9, 11, 13, 15], [9, 11, 12, 14], [8, 10, 12, 14], [8, 9, 11, 13],
    [7, 9, 11, 12], [7, 9, 10, 12], [7, 8, 10, 11], [6, 8, 9, 11], [6, 7, 9, 10], [6, 7, 8, 9], [2, 2, 2, 2],
  ]

  /// Table 9-53's `transIdxLps`: the state after a less probable symbol (after a more probable one it is one more, to 62).
  static let transIdxLps: [UInt8] = [
    0, 0, 1, 2, 2, 4, 4, 5, 6, 7, 8, 9, 9, 11, 11, 12, 13, 13, 15, 15, 16, 16, 18, 18, 19, 19, 21, 21, 22, 22, 23, 24,
    24, 25, 26, 26, 27, 27, 28, 29, 29, 30, 30, 30, 31, 32, 32, 33, 33, 33, 34, 34, 35, 35, 35, 36, 36, 36, 37, 37, 37,
    38, 38, 63,
  ]

  /// A context: its state and the more probable symbol.
  public struct Context: Equatable, Sendable {
    public var state: Int
    public var mps: Int

    /// The context an `initValue` (Table 9-5 onward) gives at a slice quantiser (9.3.2.2).
    public init(initValue: Int, qp: Int) {
      let slope = initValue >> 4
      let offset = initValue & 15
      let m = slope * 5 - 45
      let n = (offset << 3) - 16
      let pre = max(1, min(126, ((m * max(0, min(51, qp))) >> 4) + n))
      mps = pre > 63 ? 1 : 0
      state = mps == 1 ? pre - 64 : 63 - pre
    }
  }

  /// The slice segment's data so far, a bit at a time.
  public private(set) var out = StreamBitWriter()
  var low = 0
  var range = 510
  var firstBit = true
  var outstanding = 0

  public init() {}

  mutating func put(_ b: Int) {
    if firstBit {
      firstBit = false
    } else {
      out.bit(b)
    }
    while outstanding > 0 {
      out.bit(1 - b)
      outstanding -= 1
    }
  }

  mutating func renormalise() {
    while range < 256 {
      if low < 256 {
        put(0)
      } else if low >= 512 {
        low -= 512
        put(1)
      } else {
        low -= 256
        outstanding += 1
      }
      range <<= 1
      low <<= 1
    }
  }

  /// Encodes `bin` with `context`, which adapts.
  public mutating func encode(_ bin: Int, _ context: inout Context) {
    let q = (range >> 6) & 3
    let lps = Int(Self.rangeTabLps[context.state][q])
    range -= lps
    if bin != context.mps {
      low += range
      range = lps
      if context.state == 0 { context.mps = 1 - context.mps }
      context.state = Int(Self.transIdxLps[context.state])
    } else if context.state < 62 {
      context.state += 1
    }
    renormalise()
  }

  /// Encodes a terminating bin (`end_of_slice_segment_flag`, `pcm_flag`): a 1 flushes the encoder.
  public mutating func encodeTerminate(_ bin: Int) {
    range -= 2
    if bin != 0 {
      low += range
      range = 2
      renormalise()
      put((low >> 9) & 1)
      out.bits(UInt32(((low >> 7) & 3) | 1), 2)
    } else {
      renormalise()
    }
  }

  /// Starts again after the flush that precedes PCM samples (9.3.2.5): the contexts are kept, the arithmetic code is not.
  public mutating func restart() {
    low = 0
    range = 510
    firstBit = true
    outstanding = 0
  }

  /// Whole bytes of the data (after a flush, byte-aligned) written straight into it: PCM samples.
  public mutating func writeAligned(_ bytes: [UInt8]) {
    out.alignZero()
    for b in bytes { out.bits(UInt32(b), 8) }
  }

  /// Zero bits to the next byte (`pcm_alignment_zero_bit`s, or the trailing bits' zeros after the flush's last one).
  public mutating func alignZero() { out.alignZero() }
}
