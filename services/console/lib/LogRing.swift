// SPDX-License-Identifier: BSD-3-Clause

// The kernel's log ring, as its two readers have it: the console, and the
// program that shows the log during the kernel's self-tests
// (kernel/user/programs/screenlog).

/// The ring as the kernel makes it, and a record in it: a sequence (8
/// bytes), its time (8, ns since the kernel started), a core (2), its
/// length (2, at 18) and from 24 up to 40 bytes of the text the kernel's
/// console was written. A record isn't a line: a line is as many as it takes.
public enum LogRing {
  public static let slotSize = 64
  public static let slotCount = 512
  public static let format: UInt64 = 0x4c4f_4701
  static let header = 24

  public static func record(_ slot: [UInt8]) -> (time: UInt64, text: [UInt8]) {
    var time: UInt64 = 0
    for i in 0..<8 { time |= UInt64(slot[8 + i]) << (8 * UInt64(i)) }
    let length = min(Int(slot[18]) | Int(slot[19]) << 8, slotSize - header)
    return (time, Array(slot[header..<header + length]))
  }
}

/// The records' text as it is shown, a line's first with its time before it.
public struct LogText: Sendable {
  /// Whether the log's next byte starts a line (it gets its time).
  var atLineStart = true

  public init() {}

  public mutating func shown(time: UInt64, _ text: [UInt8]) -> [UInt8] {
    var shown: [UInt8] = []
    for b in text {
      if atLineStart {
        let ms = time / 1_000_000
        shown.append(UInt8(ascii: "["))
        Self.digits(ms / 1000, 5, into: &shown)
        shown.append(UInt8(ascii: "."))
        Self.digits(ms % 1000, 3, into: &shown)
        shown.append(UInt8(ascii: "]"))
        shown.append(UInt8(ascii: " "))
      }
      shown.append(b)
      atLineStart = b == 0x0A
    }
    return shown
  }

  static func digits(_ v: UInt64, _ width: Int, into out: inout [UInt8]) {
    let s = Array(String(v).utf8)
    for _ in 0..<max(0, width - s.count) { out.append(UInt8(ascii: "0")) }
    out += s
  }
}
