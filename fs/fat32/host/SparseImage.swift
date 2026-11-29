// SPDX-License-Identifier: BSD-3-Clause

// A disk image kept as its non-zero 4 KiB pieces: how the test fixture a
// Mac's own tools made (a FAT32 volume of 40 MiB, almost all zeros) is
// committed. `vx fat pack` makes one; the tests unpack it to a file.
//
// "FATSPRS1", the image's size (8 bytes), then for each run of non-zero
// pieces its offset (8), its length (4) and its bytes, little-endian.

import Fat32
import HostSystem

public enum SparseImage {
  static let piece = 4096
  static let magic = Array("FATSPRS1".utf8)

  public static func pack(path: String) throws(FatError) -> [UInt8] {
    let fd = open(path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { throw .io }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0 else { throw .io }
    let size = UInt64(st.st_size)
    var out = magic
    for k in 0..<8 { out.append(UInt8(truncatingIfNeeded: size >> (8 * UInt64(k)))) }
    var buffer = [UInt8](repeating: 0, count: piece)
    var runStart: UInt64? = nil
    var run: [UInt8] = []
    func finish() {
      guard let start = runStart else { return }
      for k in 0..<8 { out.append(UInt8(truncatingIfNeeded: start >> (8 * UInt64(k)))) }
      for k in 0..<4 { out.append(UInt8(truncatingIfNeeded: UInt32(run.count) >> (8 * UInt32(k)))) }
      out += run
      runStart = nil
      run = []
    }
    var at: UInt64 = 0
    while at < size {
      let n = Int(min(UInt64(piece), size - at))
      let got = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, n, off_t(at)) }
      guard got == n else { throw .io }
      if buffer[0..<n].contains(where: { $0 != 0 }) {
        if runStart == nil { runStart = at }
        run += buffer[0..<n]
      } else {
        finish()
      }
      at += UInt64(n)
    }
    finish()
    return out
  }

  public static func unpack(_ packed: [UInt8], to path: String) throws(FatError) {
    guard packed.count >= 16, Array(packed[0..<8]) == magic else { throw .io }
    func u64(_ o: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(packed[o + $1]) << (8 * UInt64($1)) } }
    func u32(_ o: Int) -> Int { (0..<4).reduce(0) { $0 | Int(packed[o + $1]) << (8 * $1) } }
    let fd = open(path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
    guard fd >= 0 else { throw .io }
    defer { close(fd) }
    guard ftruncate(fd, off_t(u64(8))) == 0 else { throw .io }
    var at = 16
    while at < packed.count {
      guard at + 12 <= packed.count else { throw .io }
      let offset = u64(at), length = u32(at + 8)
      at += 12
      guard at + length <= packed.count else { throw .io }
      let part = Array(packed[at..<(at + length)])
      let n = part.withUnsafeBytes { pwrite(fd, $0.baseAddress, length, off_t(offset)) }
      guard n == length else { throw .io }
      at += length
    }
  }
}
