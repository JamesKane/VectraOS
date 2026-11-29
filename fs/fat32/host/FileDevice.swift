// SPDX-License-Identifier: BSD-3-Clause

// A FAT32 volume's device on the host: an image file, or a window of one
// (a partition of a disk image), for `vx fat`, `vx disk` and the tests.

import Fat32
import HostSystem

public final class FatFile: Sendable {
  let fd: Int32
  init(_ fd: Int32) { self.fd = fd }
  deinit { close(fd) }
}

public struct FileFatDevice: FatDevice {
  public let sectorSize: Int
  public let byteCount: UInt64
  let file: FatFile
  let base: UInt64

  /// `path`'s bytes from `offset` for `length` (the rest of the file if
  /// nil) as a device of `sectorSize`-byte sectors.
  public init(path: String, offset: UInt64 = 0, length: UInt64? = nil, sectorSize: Int = 512, writable: Bool = true)
    throws(FatError)
  {
    let fd = open(path, (writable ? O_RDWR : O_RDONLY) | O_CLOEXEC)
    guard fd >= 0 else { throw .io }
    file = FatFile(fd)
    var st = stat()
    guard fstat(fd, &st) == 0 else { throw .io }
    let size = UInt64(st.st_size)
    guard offset <= size else { throw .io }
    base = offset
    byteCount = min(length ?? size - offset, size - offset) / UInt64(sectorSize) * UInt64(sectorSize)
    self.sectorSize = sectorSize
  }

  public mutating func read(at offset: UInt64, count: Int) throws(FatError) -> [UInt8] {
    guard offset + UInt64(count) <= byteCount else { throw .io }
    var bytes = [UInt8](repeating: 0, count: count)
    let n = bytes.withUnsafeMutableBytes { pread(file.fd, $0.baseAddress, count, off_t(base + offset)) }
    guard n == count else { throw .io }
    return bytes
  }

  public mutating func write(at offset: UInt64, _ bytes: [UInt8]) throws(FatError) {
    guard offset + UInt64(bytes.count) <= byteCount else { throw .io }
    let n = bytes.withUnsafeBytes { pwrite(file.fd, $0.baseAddress, bytes.count, off_t(base + offset)) }
    guard n == bytes.count else { throw .io }
  }

  public mutating func flush() throws(FatError) {
    guard fsync(file.fd) == 0 else { throw .io }
  }
}
