// SPDX-License-Identifier: BSD-3-Clause

// The kernel panic record's format (D191): what a writer stores, a reader
// accepts, and what one bad byte does to it.

import CrashLog
import Testing

private final class Region {
  let base: UnsafeMutableRawPointer
  let size: Int
  init(_ size: Int) {
    self.size = size
    base = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
    base.initializeMemory(as: UInt8.self, repeating: 0xAB, count: size)  // RAM after a reset holds anything
  }
  deinit { base.deallocate() }
  var bytes: UnsafeRawBufferPointer { UnsafeRawBufferPointer(start: base, count: size) }

  func write(_ message: String, previous: CrashLog.Info? = nil) {
    var w = CrashLogWriter(base: base, capacity: size, previous: previous, cpu: 3, time: 123_456_789,
                           imageBase: 0xffff_ff80_0020_0000, linkBase: 0xffff_ffff_8000_0000, arch: CrashLog.Arch.arm64)
    w.begin(CrashLog.Tag.message)
    for b in message.utf8 { w.append(b) }
    w.begin(CrashLog.Tag.backtrace)
    for b in "0x1000\n0x2000\n".utf8 { w.append(b) }
    w.begin(CrashLog.Tag.log)
    for b in "[00001.000]     0:    0> boot\n".utf8 { w.append(b) }
    w.finish()
  }

  func text(_ tag: UInt32) -> String? {
    let span = RawSpan(_unsafeStart: base, byteCount: size)
    guard let info = CrashLog.parse(span), let range = CrashLog.section(tag, in: span, info) else { return nil }
    return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[range]), as: UTF8.self)
  }

  func parse() -> CrashLog.Info? {
    CrashLog.parse(RawSpan(_unsafeStart: base, byteCount: size))
  }
}

@Suite("Crash log record")
struct CrashLogTests {
  @Test func roundTrip() throws {
    let r = Region(4096)
    r.write("unhandled exception")
    let info = try #require(r.parse())
    #expect(info.state == CrashLog.State.fresh)
    #expect(info.sequence == 1 && info.overwritten == 0 && info.cpu == 3)
    #expect(info.time == 123_456_789 && info.arch == CrashLog.Arch.arm64 && info.sections == 3)
    #expect(info.imageBase == 0xffff_ff80_0020_0000 && info.linkBase == 0xffff_ffff_8000_0000)
    #expect(r.text(CrashLog.Tag.message) == "unhandled exception")
    #expect(r.text(CrashLog.Tag.backtrace) == "0x1000\n0x2000\n")
    #expect(r.text(CrashLog.Tag.log) == "[00001.000]     0:    0> boot\n")
    #expect(r.text(CrashLog.Tag.report) == nil)
  }

  @Test func blankAndGarbageAreNoRecord() {
    let r = Region(4096)
    #expect(r.parse() == nil)  // 0xAB everywhere
    r.base.initializeMemory(as: UInt8.self, repeating: 0, count: r.size)
    #expect(r.parse() == nil)
    #expect(CrashLog.parse(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(start: r.base, count: 64))) == nil)
  }

  @Test func anyFlippedByteIsCaught() throws {
    let r = Region(4096)
    r.write("kernel stack overflow")
    let info = try #require(r.parse())
    let used = CrashLog.headerSize + info.length
    for i in 0..<used {
      // The state word is the one thing the checksum leaves out.
      if i >= 12 && i < 16 { continue }
      let was = r.base.load(fromByteOffset: i, as: UInt8.self)
      r.base.storeBytes(of: was ^ 0x10, toByteOffset: i, as: UInt8.self)
      #expect(r.parse() == nil, "byte \(i)")
      r.base.storeBytes(of: was, toByteOffset: i, as: UInt8.self)
    }
    #expect(r.parse() != nil)
  }

  @Test func shownKeepsTheChecksumAndClearEndsIt() {
    let r = Region(4096)
    r.write("x")
    CrashLog.markShown(r.base)
    #expect(r.parse()?.state == CrashLog.State.shown)
    CrashLog.clear(r.base)
    #expect(r.parse() == nil)
  }

  @Test func aSecondPanicCountsTheFirstItReplacedUnread() throws {
    let r = Region(4096)
    r.write("first")
    let first = try #require(r.parse())
    r.write("second", previous: first)
    let second = try #require(r.parse())
    #expect(second.sequence == 2 && second.overwritten == 1)
    CrashLog.markShown(r.base)
    let shown = try #require(r.parse())
    r.write("third", previous: shown)
    let third = try #require(r.parse())
    #expect(third.sequence == 3 && third.overwritten == 1, "a shown record isn't lost by being replaced")
    #expect(r.text(CrashLog.Tag.message) == "third")
  }

  @Test func aFullRegionKeepsWhatFitsAndCountsTheRest() throws {
    let r = Region(CrashLog.headerSize + 64)
    var w = CrashLogWriter(base: r.base, capacity: r.size, previous: nil, cpu: 0, time: 0, imageBase: 0, linkBase: 0,
                           arch: 1)
    w.begin(CrashLog.Tag.message)
    for _ in 0..<100 { w.append(UInt8(ascii: "m")) }
    w.begin(CrashLog.Tag.log)  // no room for it
    w.append(UInt8(ascii: "l"))
    w.finish()
    let info = try #require(r.parse())
    #expect(w.dropped >= 36)
    #expect(info.length <= 64)
    #expect(r.text(CrashLog.Tag.message)?.utf8.count == 56)
    #expect(r.text(CrashLog.Tag.log) == nil)
  }

  @Test func aWriterThatDiesLeavesNoRecord() {
    let r = Region(4096)
    r.write("first")
    var w = CrashLogWriter(base: r.base, capacity: r.size, previous: nil, cpu: 0, time: 0, imageBase: 0, linkBase: 0,
                           arch: 1)
    w.begin(CrashLog.Tag.message)
    w.append(UInt8(ascii: "x"))
    // no finish: the panic path was itself cut short
    #expect(r.parse() == nil)
  }

  @Test func crcMatchesTheStandardCheckValue() {
    let text = Array("123456789".utf8)
    let c = text.withUnsafeBytes { CrashLog.crc32c(0xFFFF_FFFF, RawSpan(_unsafeBytes: $0), 0..<9) ^ 0xFFFF_FFFF }
    #expect(c == 0xE306_9283)  // CRC-32C("123456789")
  }
}
