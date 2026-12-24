// SPDX-License-Identifier: BSD-3-Clause

// FAT32's pieces that need no volume: the errors, the device a volume sits
// on, the time stamps, and little-endian fields. Written from Microsoft's
// FAT32 File System Specification (the on-disk layouts, the time formats,
// the name rules) and checked against the host's own tools (newfs_msdos,
// fsck_msdos); no GPL source was read.

/// What a FAT32 operation fails with.
public enum FatError: Error, Equatable, Sendable {
  /// The device failed a read, write or flush, or the request is past its end.
  case io
  /// Not a FAT32 volume: FAT12, FAT16 and exFAT are not served (D132).
  case notFat32
  /// The volume's own structures contradict themselves.
  case corrupt
  case notFound
  case exists
  case notDirectory
  case isDirectory
  case notEmpty
  /// A name FAT can't hold: empty, over 255 UTF-16 units, bad UTF-8, a
  /// reserved character, or ending in a space or a period.
  case badName
  /// No free cluster, or a directory at its 65536 entries.
  case noSpace
  /// A file past 4 GiB - 1.
  case tooBig
  case readOnly
  /// A partition too small for FAT32's 65525 clusters.
  case tooSmall

  /// What went wrong, for a log line and fatfs(4)'s `status`.
  public var text: String {
    switch self {
    case .io: "i/o error"
    case .notFat32: "not a FAT32 volume"
    case .corrupt: "corrupt"
    case .notFound: "not found"
    case .exists: "exists"
    case .notDirectory: "not a directory"
    case .isDirectory: "is a directory"
    case .notEmpty: "directory not empty"
    case .badName: "bad name"
    case .noSpace: "no space"
    case .tooBig: "too big"
    case .readOnly: "read-only"
    case .tooSmall: "too small"
    }
  }
}

/// The bytes a volume lives on: a partition, from byte 0. Reads and writes
/// are in multiples of `sectorSize` at its multiples; a volume does its own
/// read-modify-write for anything finer. `flush` makes every write answered
/// before it durable: the volume's one barrier.
public protocol FatDevice {
  var sectorSize: Int { get }
  var byteCount: UInt64 { get }
  mutating func read(at offset: UInt64, count: Int) throws(FatError) -> [UInt8]
  mutating func write(at offset: UInt64, _ bytes: [UInt8]) throws(FatError)
  mutating func flush() throws(FatError)
}

@inline(__always) func le16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
@inline(__always) func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
  UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
}
@inline(__always) func put16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) {
  b[o] = UInt8(truncatingIfNeeded: v)
  b[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
}
@inline(__always) func put32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
  b[o] = UInt8(truncatingIfNeeded: v)
  b[o + 1] = UInt8(truncatingIfNeeded: v >> 8)
  b[o + 2] = UInt8(truncatingIfNeeded: v >> 16)
  b[o + 3] = UInt8(truncatingIfNeeded: v >> 24)
}

/// A FAT time stamp: a date (years from 1980, month, day), a time of day
/// in two-second steps, and tenths of a second to 1.99 s for the creation
/// time. VectraOS writes UTC, as the volumes it makes are read by firmware
/// that has no time zone.
public struct FatTime: Equatable, Sendable {
  public var date: UInt16
  public var time: UInt16
  public var tenths: UInt8

  public init(date: UInt16, time: UInt16, tenths: UInt8 = 0) {
    self.date = date
    self.time = time
    self.tenths = tenths
  }

  /// Nanoseconds since the Unix epoch, clamped to 1980 .. 2107.
  public init(unixNanoseconds ns: Int64) {
    var seconds = ns >= 0 ? ns / 1_000_000_000 : -((-ns + 999_999_999) / 1_000_000_000)
    let millis = Int(ns >= 0 ? (ns % 1_000_000_000) / 1_000_000 : 0)
    let first: Int64 = 315_532_800  // 1980-01-01
    let last: Int64 = 4_354_819_199  // 2107-12-31 23:59:59
    if seconds < first { seconds = first }
    if seconds > last { seconds = last }
    let days = seconds / 86_400, rest = Int(seconds % 86_400)
    let (y, m, d) = FatTime.civil(days: days)
    date = UInt16((y - 1980) << 9 | m << 5 | d)
    time = UInt16((rest / 3600) << 11 | ((rest / 60) % 60) << 5 | (rest % 60) / 2)
    tenths = UInt8(((rest % 2) * 1000 + millis) / 10)
  }

  /// Nanoseconds since the Unix epoch; the tenths count only when `precise`.
  public func unixNanoseconds(precise: Bool = false) -> Int64 {
    let y = 1980 + Int(date >> 9), m = max(1, min(12, Int(date >> 5) & 15)), d = max(1, Int(date) & 31)
    let days = FatTime.days(year: y, month: m, day: d)
    let s = Int64(time >> 11) * 3600 + Int64((time >> 5) & 63) * 60 + Int64(time & 31) * 2
    var ns = (days * 86_400 + min(s, 86_399)) * 1_000_000_000
    if precise { ns += Int64(tenths) * 10_000_000 }
    return ns
  }

  /// Days since 1970-01-01 of a civil date (proleptic Gregorian).
  static func days(year: Int, month: Int, day: Int) -> Int64 {
    let y = Int64(month <= 2 ? year - 1 : year)
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let mp = Int64((month + 9) % 12)
    let doy = (153 * mp + 2) / 5 + Int64(day) - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146_097 + doe - 719_468
  }

  static func civil(days z0: Int64) -> (Int, Int, Int) {
    let z = z0 + 719_468
    let era = (z >= 0 ? z : z - 146_096) / 146_097
    let doe = z - era * 146_097
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = Int(doy - (153 * mp + 2) / 5 + 1)
    let m = Int(mp < 10 ? mp + 3 : mp - 9)
    let y = Int(yoe + era * 400) + (m <= 2 ? 1 : 0)
    return (y, m, d)
  }
}
