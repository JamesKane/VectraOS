// SPDX-License-Identifier: BSD-3-Clause

// A codec's firmware image, a `.fwb` file (linlon-vpu 03 section 3.1): its
// 0xB4-byte header, the pages the image needs in a session's address space and
// the protocol version it speaks. Parsing reads and loads nothing.

/// Why an image was refused.
public enum VPUFirmwareError: Error, Equatable, Sendable, CustomStringConvertible {
  case tooShort(Int)
  case textPastFile(textLength: Int, fileSize: Int)
  case unsupportedProtocol(major: Int)
  case bssBitmapTooLong(Int)
  case unalignedBSS(UInt32)
  case sharedWindowUnaligned(start: UInt32)
  case regionOverflow(UInt32)

  public var description: String {
    switch self {
    case .tooShort(let n): return "\(n) bytes, under the 180-byte header"
    case .textPastFile(let t, let f): return "text_length \(t) is past the file's \(f) bytes"
    case .unsupportedProtocol(let m): return "host-interface protocol major \(m) (2 and 3 are known)"
    case .bssBitmapTooLong(let n): return "bss_bitmap_size \(n) is over 512"
    case .unalignedBSS(let a): return "bss_start_address \(vpuHex(UInt64(a))) is not page aligned"
    case .sharedWindowUnaligned(let a): return "master_rw_start_address \(vpuHex(UInt64(a))) is not page aligned"
    case .regionOverflow(let a): return "the image's pages reach \(vpuHex(UInt64(a))), past its 1 MiB instance"
    }
  }
}

public struct VPUFirmwareImage: Equatable, Sendable {
  public static let headerSize = 0xB4
  public static let pageSize = 4096
  /// An instance's region: 1 MiB of virtual address space (02 section 2.3.1).
  public static let instanceSize: UInt32 = 0x10_0000
  /// The first text byte's offset in an instance (02 section 2.3.3).
  public static let textOffset: UInt32 = 0x1000

  public var protocolMinor: Int
  public var protocolMajor: Int
  public var info: String
  public var partNumber: String
  public var svnRevision: String
  public var version: String
  public var textLength: Int
  public var bssStart: UInt32
  public var bssBitmapSize: Int
  public var bssBitmap: [UInt32]
  public var masterStart: UInt32
  public var masterSize: UInt32
  public var fileSize: Int

  /// The version string says the firmware expects checksummed host messages (03 section 3.1.1: it contains `-sum`).
  public var wantsChecksums: Bool { VPUFirmwareImage.contains(version, "-sum") }

  /// `info`, the version and the protocol, as one line.
  public var summary: String {
    "\(info), \(partNumber) \(version), host-interface protocol \(protocolMajor).\(protocolMinor), "
      + "\(textLength) bytes of text, \(fileSize) in the file"
  }

  public static func parse(_ file: [UInt8]) throws(VPUFirmwareError) -> VPUFirmwareImage {
    guard file.count >= headerSize else { throw .tooShort(file.count) }
    func u32(_ o: Int) -> UInt32 {
      UInt32(file[o]) | UInt32(file[o + 1]) << 8 | UInt32(file[o + 2]) << 16 | UInt32(file[o + 3]) << 24
    }
    var bitmap: [UInt32] = []
    for i in 0..<16 { bitmap.append(u32(0x6C + 4 * i)) }
    let image = VPUFirmwareImage(
      protocolMinor: Int(file[4]), protocolMajor: Int(file[5]), info: text(file, 0x08, 56), partNumber: text(file, 0x40, 8),
      svnRevision: text(file, 0x48, 8), version: text(file, 0x50, 16), textLength: Int(u32(0x60)), bssStart: u32(0x64),
      bssBitmapSize: Int(u32(0x68)), bssBitmap: bitmap, masterStart: u32(0xAC), masterSize: u32(0xB0), fileSize: file.count)
    guard image.textLength <= file.count else { throw .textPastFile(textLength: image.textLength, fileSize: file.count) }
    guard image.protocolMajor == 2 || image.protocolMajor == 3 else { throw .unsupportedProtocol(major: image.protocolMajor) }
    guard image.bssBitmapSize <= 512 else { throw .bssBitmapTooLong(image.bssBitmapSize) }
    guard image.bssStart % 4096 == 0 else { throw .unalignedBSS(image.bssStart) }
    guard image.masterStart % 4096 == 0 else { throw .sharedWindowUnaligned(start: image.masterStart) }
    let top = max(
      textOffset + UInt32(image.textPages) * 4096, image.bssStart + UInt32(image.bssBitmapSize) * 4096,
      image.masterStart + image.masterSize)
    guard top <= instanceSize else { throw .regionOverflow(top) }
    return image
  }

  /// Pages of text: `text_length` rounded up.
  public var textPages: Int { (textLength + 4095) / 4096 }

  /// What page `i` of the BSS is (03 section 3.1.1): in the shared window whatever its bit, else private when
  /// its bit is set, else not needed.
  public enum BSSPage: Equatable, Sendable { case shared, privatePage, none }

  public func bssPage(_ i: Int) -> BSSPage {
    let address = UInt64(bssStart) + UInt64(i) * 4096
    if masterSize != 0 && address >= UInt64(masterStart) && address < UInt64(masterStart) + UInt64(masterSize) { return .shared }
    if i < 512 && bssBitmap[i / 32] >> UInt32(i % 32) & 1 != 0 { return .privatePage }
    return .none
  }

  public var privatePages: Int {
    var n = 0
    for i in 0..<bssBitmapSize where bssPage(i) == .privatePage { n += 1 }
    return n
  }

  public var sharedPages: Int {
    var n = 0
    for i in 0..<bssBitmapSize where bssPage(i) == .shared { n += 1 }
    return n
  }

  /// The shared window's pages that no bit of the BSS bitmap range covers are not counted in `sharedPages`;
  /// the window is mapped in whole where it lies outside the bitmap's range (it normally lies inside).
  public var sharedWindowPages: Int { Int((masterSize + 4095) / 4096) }

  static func text(_ file: [UInt8], _ offset: Int, _ length: Int) -> String {
    var bytes: [UInt8] = []
    for i in 0..<length {
      let b = file[offset + i]
      if b == 0 { break }
      bytes.append(b >= 0x20 && b < 0x7F ? b : 0x3F)
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  static func contains(_ s: String, _ part: String) -> Bool {
    let a = Array(s.utf8)
    let b = Array(part.utf8)
    if b.isEmpty { return true }
    if a.count < b.count { return false }
    for i in 0...(a.count - b.count) {
      var same = true
      for j in 0..<b.count where a[i + j] != b[j] {
        same = false
        break
      }
      if same { return true }
    }
    return false
  }
}
