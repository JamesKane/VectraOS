// SPDX-License-Identifier: BSD-3-Clause

// Checks from the libc's review (wave 5 of docs/review.md): each fails
// until the code it names is fixed. They run the formatter and the scanner
// on in-memory arguments, so they need no oracle and no platform's libc.

@testable import LibC
import Testing

/// printf arguments: one double, then nothing.
struct OneDouble: FormatArguments {
  var value: Double
  mutating func integer(_ size: Int) -> UInt64 { 0 }
  mutating func double() -> Double { value }
  mutating func longDouble() -> FloatValue { FloatValue(value) }
  mutating func pointer() -> UInt { 0 }
  mutating func string() -> UnsafePointer<UInt8>? { nil }
}

struct CollectingSink: FormatSink {
  var bytes: [UInt8] = []
  mutating func put(_ byte: UInt8) { bytes.append(byte) }
}

/// scanf's pointers: one, to the caller's storage.
struct OnePointer: ScanArguments {
  var target: UnsafeMutableRawPointer?
  mutating func pointer() -> UnsafeMutableRawPointer? { target }
}

@Suite("libc review")
struct LibcReviewTests {
  /// A precision past what the output buffer holds is still printed whole:
  /// `%.1500f` of 1.0 is "1." and 1500 zeros, and the count says so. The
  /// float buffer (1300 bytes) drops the rest, and the count with it.
  @Test("printf: a precision of 1500 is not cut at the float buffer's size")
  func longPrecision() {
    var args = OneDouble(value: 1.0)
    var sink = CollectingSink()
    let n = Array("%.1500f\0".utf8).withUnsafeBufferPointer { format($0.baseAddress!, &args, &sink) }
    #expect(n == 1502)
    #expect(sink.bytes.count == 1502)
    #expect(sink.bytes.prefix(2).elementsEqual("1.".utf8))
    #expect(sink.bytes.dropFirst(2).allSatisfy { $0 == 0x30 })
  }

  /// The integer digits plus the fraction past the buffer: 1e300 has 301
  /// integer digits, and `%.1000f` prints 1000 after the point.
  @Test("printf: 301 integer digits and 1000 fraction digits are all printed")
  func longFixed() {
    var args = OneDouble(value: 1e300)
    var sink = CollectingSink()
    let n = Array("%.1000f\0".utf8).withUnsafeBufferPointer { format($0.baseAddress!, &args, &sink) }
    #expect(n == 301 + 1 + 1000)
    #expect(sink.bytes.count == 301 + 1 + 1000)
  }

  /// A number's digits past the scanner's text buffer are not dropped: a
  /// value of 100 zeros and a 5 is 5. The 80-byte buffer kept the zeros and
  /// lost the 5, so the value was 0.
  @Test("scanf: %d of a zero-padded number longer than the text buffer")
  func longIntegerText() {
    var input = Array(repeating: UInt8(0x30), count: 100) + [0x35, 0]
    var value: Int32 = -1
    let assigned = withUnsafeMutablePointer(to: &value) { p -> Int32 in
      var args = OnePointer(target: UnsafeMutableRawPointer(p))
      return Array("%d\0".utf8).withUnsafeBufferPointer { f in
        input.withUnsafeMutableBufferPointer { scan($0.baseAddress!, f.baseAddress!, &args) }
      }
    }
    #expect(assigned == 1)
    #expect(value == 5)
  }

  /// Likewise a float past 511 characters: "0.", 520 zeros, "1e521" is 1.0,
  /// not the 0 its first 511 characters make.
  @Test("scanf: %lf of a number longer than the text buffer")
  func longFloatText() {
    var input = Array("0.".utf8) + Array(repeating: UInt8(0x30), count: 520) + Array("1e521".utf8) + [0]
    var value: Double = -1
    let assigned = withUnsafeMutablePointer(to: &value) { p -> Int32 in
      var args = OnePointer(target: UnsafeMutableRawPointer(p))
      return Array("%lf\0".utf8).withUnsafeBufferPointer { f in
        input.withUnsafeMutableBufferPointer { scan($0.baseAddress!, f.baseAddress!, &args) }
      }
    }
    #expect(assigned == 1)
    #expect(value == 1.0)
  }
}
