// SPDX-License-Identifier: BSD-3-Clause

// Dates as text and as seconds since 1970, against the C library's calendar:
// random seconds from 1970 to 2199 both ways, and texts that are no date.

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import RTC
import Testing

@Test func datesMatchGmtime() {
  var state: UInt64 = 0x7274_63
  func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state >> 11
  }
  func pad(_ v: Int32) -> String { v < 10 ? "0\(v)" : "\(v)" }
  for i in 0..<20_000 {
    var seconds = time_t(next() % 7_258_118_400)
    var t = tm()
    gmtime_r(&seconds, &t)
    let text = "\(t.tm_year + 1900)-\(pad(t.tm_mon + 1))-\(pad(t.tm_mday))T\(pad(t.tm_hour)):\(pad(t.tm_min)):\(pad(t.tm_sec))Z"
    #expect(RTC.text(unixSeconds: Int64(seconds)) == text, "case \(i)")
    #expect(RTC.unixNanoseconds(text: text) == Int64(seconds) * 1_000_000_000, "case \(i): \(text)")
  }
  #expect(RTC.text(unixSeconds: -1) == "1969-12-31T23:59:59Z")
}

@Test func onlyADateIsOne() {
  // 2026-11-01T18:04:05Z is 1793556245 s after the epoch.
  #expect(RTC.unixNanoseconds(text: "2026-11-01T18:04:05Z\n") == Int64(1_793_556_245_000_000_000))
  #expect(RTC.unixNanoseconds(text: "1970-01-01T00:00:00") == 0)
  for bad in ["2026-02-29T00:00:00Z", "2026-13-01T00:00:00Z", "2026-11-01T24:00:00Z", "2026-11-01 18:04:05Z", "2026-11-01T18:04:05X", ""] {
    #expect(RTC.unixNanoseconds(text: bad) == nil, "\(bad)")
  }
}
