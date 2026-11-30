// SPDX-License-Identifier: BSD-3-Clause

// What the FAT32 tests share: images, the host's own tools (the Mac's
// newfs_msdos and fsck_msdos, used where they exist), a device that
// records its writes, and a few walks.

@testable import Fat32
import Fat32Host
import Foundation

typealias FileVolume = Volume<FileFatDevice>

let testTime = FatTime(unixNanoseconds: 1_793_000_000_000_000_000)

/// The process's scratch directory, removed when it exits: its images are
/// hundreds of MB, and left behind they filled brimstone's /tmp.
let scratchDir: String = {
  let dir = NSTemporaryDirectory() + "fat32-tests-\(getpid())"
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  atexit { try? FileManager.default.removeItem(atPath: scratchDir) }
  return dir
}()

func scratch(_ name: String) -> String {
  let path = scratchDir + "/" + name
  try? FileManager.default.removeItem(atPath: path)
  return path
}

func pattern(_ seed: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: ($0 &* 31 &+ seed &* 7) % 251) } }

func bytes(_ s: String) -> [UInt8] { Array(s.utf8) }

/// The host's tool at `path`, if it is there.
func tool(_ path: String) -> String? { FileManager.default.isExecutableFile(atPath: path) ? path : nil }

@discardableResult
func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: path)
  p.arguments = args
  let pipe = Pipe()
  p.standardOutput = pipe
  p.standardError = pipe
  do { try p.run() } catch { return (-1, "can't run \(path)") }
  let data = pipe.fileHandleForReading.readDataToEndOfFile()
  p.waitUntilExit()
  return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

let fsck = tool("/sbin/fsck_msdos")
let newfs = tool("/sbin/newfs_msdos")

/// fsck_msdos on `path`: -n (what it finds), or -y (repaired).
func check(_ path: String, repair: Bool = false) -> (status: Int32, output: String)? {
  guard let fsck else { return nil }
  return run(fsck, [repair ? "-y" : "-n", path])
}

func makeFile(_ path: String, size: UInt64) {
  let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
  precondition(fd >= 0)
  precondition(ftruncate(fd, off_t(size)) == 0)
  close(fd)
}

/// A new FAT32 volume of `size` bytes in a file, made by our own mkfs.
func formatted(_ name: String, size: UInt64 = 40 << 20, sector: Int = 512, label: String = "VECTRA") throws -> String {
  let path = scratch(name)
  makeFile(path, size: size)
  var d = try FileFatDevice(path: path, sectorSize: sector)
  try FileVolume.format(&d, label: bytes(label), volumeID: 0x1234_5678, now: testTime)
  return path
}

func mount(_ path: String, readOnly: Bool = false, sector: Int = 512) throws -> FileVolume {
  try FileVolume(try FileFatDevice(path: path, sectorSize: sector, writable: !readOnly), readOnly: readOnly)
}

func walk<D: FatDevice>(_ v: inout Volume<D>, _ path: String) throws -> Entry? {
  var at = v.root
  for part in path.split(separator: "/") {
    guard let e = try v.lookup(at, Array(part.utf8)) else { return nil }
    at = e
  }
  return at
}

func contents<D: FatDevice>(_ v: inout Volume<D>, _ path: String) throws -> [UInt8]? {
  guard var e = try walk(&v, path), !e.isDirectory else { return nil }
  return try v.read(&e, offset: 0, count: Int(e.size))
}

/// A file made at `path` (its directories too) with `data`.
@discardableResult
func put<D: FatDevice>(_ v: inout Volume<D>, _ path: String, _ data: [UInt8]) throws -> Entry {
  var at = v.root
  let parts = path.split(separator: "/").map { Array($0.utf8) }
  for part in parts.dropLast() {
    if let e = try v.lookup(at, part) {
      at = e
    } else {
      at = try v.create(at, part, directory: true, now: testTime)
    }
  }
  var file = try v.create(at, parts.last!, directory: false, now: testTime)
  try v.write(&file, offset: 0, data, now: testTime)
  return file
}

/// A device in memory that remembers what was written to it and when it
/// was flushed.
struct LogDevice: FatDevice {
  enum Op { case write(UInt64, [UInt8]), flush }
  var image: [UInt8]
  var log: [Op] = []
  let sectorSize = 512
  var byteCount: UInt64 { UInt64(image.count) }

  mutating func read(at offset: UInt64, count: Int) throws(FatError) -> [UInt8] {
    guard offset + UInt64(count) <= byteCount else { throw .io }
    return Array(image[Int(offset)..<(Int(offset) + count)])
  }

  mutating func write(at offset: UInt64, _ bytes: [UInt8]) throws(FatError) {
    guard offset + UInt64(bytes.count) <= byteCount else { throw .io }
    precondition(offset % 512 == 0 && bytes.count % 512 == 0, "writes are whole sectors")
    for i in 0..<bytes.count { image[Int(offset) + i] = bytes[i] }
    log.append(.write(offset, bytes))
  }

  mutating func flush() throws(FatError) { log.append(.flush) }
}

/// A seeded generator, so a failing cut can be run again.
struct Lcg: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return state
  }
}
