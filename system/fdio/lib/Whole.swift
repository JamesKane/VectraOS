// SPDX-License-Identifier: BSD-3-Clause

// Whole files over descriptors, for programs that move one at a time: a
// file read to its end, written from its start, and a control file told
// something.

import Node

extension FDIO {
  /// The whole of the file at `path`.
  public static func contents(_ path: String) throws(Errno) -> [UInt8] {
    let fd = try open(path, flags: OpenFlags.readOnly).get()
    defer { _ = close(fd) }
    var out: [UInt8] = []
    while true {
      let more = try read(fd, max: NodeFile.preferredIO)
      if more.isEmpty { return out }
      out += more
    }
  }

  /// The next bytes of `fd`, at most `max`; none at its end. A stream's
  /// are what it has: a read waits only while there are none.
  public static func read(_ fd: Int32, max: Int) throws(Errno) -> [UInt8] {
    var result = Result<Int, Errno>.success(0)
    let bytes = unsafe [UInt8](unsafeUninitializedCapacity: max) { b, n in
      result = unsafe read(fd, into: UnsafeMutableRawBufferPointer(b))
      n = (try? result.get()) ?? 0
    }
    _ = try result.get()
    return bytes
  }

  /// Makes the file at `path` hold `bytes`, making it if need be; with
  /// `append`, puts them after what it holds.
  public static func write(_ path: String, _ bytes: [UInt8], append: Bool = false) throws(Errno) {
    try put(path, bytes, flags: OpenFlags.create | (append ? OpenFlags.append : OpenFlags.truncate))
  }

  /// Writes `bytes` at the start of the file that is at `path` (a control
  /// file's command, an image staged): nothing is made or cut.
  public static func tell(_ path: String, _ bytes: [UInt8]) throws(Errno) { try put(path, bytes, flags: 0) }

  static func put(_ path: String, _ bytes: [UInt8], flags: Int32) throws(Errno) {
    let fd = try open(path, flags: OpenFlags.writeOnly | flags).get()
    let wrote = unsafe bytes.withUnsafeBytes { bytes.isEmpty ? .success(0) : unsafe write(fd, $0) }
    let closed = close(fd)
    _ = try wrote.get()
    try closed.get()
  }

  /// The names in the directory at `path`.
  public static func names(in path: String) throws(Errno) -> [String] {
    let entries = try openDirectory(path).get()
    var out: [String] = []
    while let e = entries.read() { if e.name != "." && e.name != ".." { out.append(e.name) } }
    return out
  }

  /// Whether there is a directory at `path`.
  public static func isDirectory(_ path: String) -> Bool { (try? status(path).get())?.isDirectory ?? false }

  /// Whether there is anything at `path`.
  public static func exists(_ path: String) -> Bool { (try? status(path).get()) != nil }
}
