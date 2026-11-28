// SPDX-License-Identifier: BSD-3-Clause

// vx fat IMAGE[@PARTITION] ls|cat|put|mkdir|rm|format ... (vx-fat(1)): a
// FAT32 volume in an image, which is a bare volume or a disk with a GUID
// partition table (its EFI system partition, or the partition named).
// The same engine as the fatfs service's (fs/fat32, D132, D186).
// `vx fat IMAGE pack OUT` and `unpack IN` keep an image's non-zero pieces.

import Fat32
import Fat32Host
import HostSystem
import ImageFormats

/// The window of `spec` ("IMAGE" or "IMAGE@NAME") a volume is on: its
/// path, byte offset and length.
func fatWindow(_ spec: String) -> (path: String, offset: UInt64, length: UInt64?) {
  let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
  let path = parts[0]
  let fd = open(path, O_RDONLY)
  guard fd >= 0 else { fail("fat: can't open \(path)") }
  defer { close(fd) }
  let read = { (offset: UInt64, count: Int) -> [UInt8]? in
    var b = [UInt8](repeating: 0, count: count)
    let n = b.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
    return n == count ? b : nil
  }
  guard let table = GPT.read(read) else {
    guard parts.count == 1 else { fail("fat: \(path) has no partition table") }
    return (path, 0, nil)
  }
  let pick = parts.count == 2 ? table.first { $0.name == parts[1] } : table.first { $0.type == GPT.efiType }
  guard let p = pick else { fail("fat: \(path): no \(parts.count == 2 ? "partition \(parts[1])" : "EFI system partition")") }
  let size = UInt64(GPT.sectorSize)
  return (path, p.first * size, (p.last + 1 - p.first) * size)
}

func fatNow() -> FatTime {
  var t = timespec()
  clock_gettime(CLOCK_REALTIME, &t)
  return FatTime(unixNanoseconds: Int64(t.tv_sec) * 1_000_000_000 + Int64(t.tv_nsec))
}

/// Makes a FAT32 volume on the partition of `path` at `offset` (vx disk's
/// efi partitions).
func fatFormat(_ path: String, offset: UInt64, length: UInt64, label: String, hidden: UInt32) {
  do throws(FatError) {
    var device = try FileFatDevice(path: path, offset: offset, length: length)
    var id = [UInt8](repeating: 0, count: 4)
    for i in 0..<4 { id[i] = UInt8.random(in: 0...255) }
    let serial = UInt32(id[0]) | UInt32(id[1]) << 8 | UInt32(id[2]) << 16 | UInt32(id[3]) << 24
    try Volume<FileFatDevice>.format(&device, label: Array(label.utf8), volumeID: serial, now: fatNow(), hiddenSectors: hidden)
  } catch {
    fail("fat: can't make a volume on \(path): \(error)")
  }
}

func fatCommand(_ args: [String]) -> Bool {
  let usage = """
    usage: vx fat IMAGE[@PARTITION] ls [PATH] | cat PATH | put LOCAL PATH | put-pattern SEED SIZE PATH | mkdir PATH
                                   | rm PATH | format [LABEL] | extract OUT
           vx fat IMAGE pack OUT | unpack IN
           vx fat pattern OUT SEED SIZE
    """
  guard args.count >= 2 else { fail(usage) }
  // The bytes `put-pattern` writes, in a file (bin/fat-test makes them too).
  if args[0] == "pattern" {
    guard args.count == 4, let seed = Int(args[2]), let size = Int(args[3]) else { fail(usage) }
    writeBytes(fatPattern(seed, size), to: args[1])
    return true
  }
  if args[1] == "pack" {
    guard args.count == 3 else { fail(usage) }
    do throws(FatError) { writeBytes(try SparseImage.pack(path: args[0]), to: args[2]) } catch { fail("fat: pack: \(error)") }
    return true
  }
  if args[1] == "unpack" {
    guard args.count == 3 else { fail(usage) }
    do throws(FatError) { try SparseImage.unpack(readBytes(args[2]), to: args[0]) } catch { fail("fat: unpack: \(error)") }
    return true
  }
  let w = fatWindow(args[0])
  let verb = args[1]
  if verb == "format" {
    guard args.count <= 3, let length = w.length ?? fileSize(w.path) else { fail(usage) }
    fatFormat(w.path, offset: w.offset, length: length, label: args.count == 3 ? args[2] : "VECTRA", hidden: UInt32(w.offset / 512))
    return true
  }
  if verb == "extract" {
    guard args.count == 3, let length = w.length ?? fileSize(w.path) else { fail(usage) }
    let fd = open(w.path, O_RDONLY), out = open(args[2], O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard fd >= 0, out >= 0 else { fail("fat: can't open") }
    var at: UInt64 = 0
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    while at < length {
      let n = Int(min(UInt64(buffer.count), length - at))
      guard buffer.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, n, off_t(w.offset + at)) }) == n,
        buffer.withUnsafeBytes({ pwrite(out, $0.baseAddress, n, off_t(at)) }) == n
      else { fail("fat: extract failed") }
      at += UInt64(n)
    }
    return true
  }
  let writes = verb == "put" || verb == "put-pattern" || verb == "mkdir" || verb == "rm"
  do throws(FatError) {
    var v = try Volume<FileFatDevice>(try FileFatDevice(path: w.path, offset: w.offset, length: w.length, writable: writes))
    func entry(_ path: String) throws(FatError) -> Entry? {
      var at = v.root
      for part in path.split(separator: "/") {
        guard let e = try v.lookup(at, Array(part.utf8)) else { return nil }
        at = e
      }
      return at
    }
    /// The directory of `path`'s parent and its last name.
    func parent(_ path: String) throws(FatError) -> (Entry, [UInt8]) {
      let names = path.split(separator: "/").map(String.init)
      guard let last = names.last else { throw .badName }
      guard let dir = try entry(names.dropLast().joined(separator: "/")), dir.isDirectory else { throw .notFound }
      return (dir, Array(last.utf8))
    }
    switch verb {
    case "ls":
      guard args.count <= 3, let dir = try entry(args.count == 3 ? args[2] : "") else { fail("fat: no such directory") }
      for e in try v.list(dir) {
        say("\(e.isDirectory ? "d" : "-") \(e.size) \(String(decoding: e.name, as: UTF8.self))")
      }
    case "cat":
      guard args.count == 3, var e = try entry(args[2]), !e.isDirectory else { fail("fat: no such file") }
      var at: UInt64 = 0
      while at < UInt64(e.size) {
        let part = try v.read(&e, offset: at, count: 1 << 16)
        if part.isEmpty { break }
        var sent = 0
        while sent < part.count {
          let n = part.withUnsafeBytes { write(1, $0.baseAddress! + sent, part.count - sent) }
          guard n > 0 else { fail("fat: can't write standard output") }
          sent += n
        }
        at += UInt64(part.count)
      }
    case "put":
      guard args.count == 4 else { fail(usage) }
      let data = readBytes(args[2])
      let (dir, name) = try parent(args[3])
      var file: Entry
      if var existing = try v.lookup(dir, name) {
        guard !existing.isDirectory else { throw .isDirectory }
        try v.resize(&existing, to: 0, now: fatNow())
        file = existing
      } else {
        file = try v.create(dir, name, directory: false, now: fatNow())
      }
      var at = 0
      while at < data.count {
        let n = min(1 << 20, data.count - at)
        try v.write(&file, offset: UInt64(at), Array(data[at..<(at + n)]), now: fatNow())
        at += n
      }
    case "put-pattern":
      guard args.count == 5, let seed = Int(args[2]), let size = Int(args[3]) else { fail(usage) }
      let (dir, name) = try parent(args[4])
      var file = try v.create(dir, name, directory: false, now: fatNow())
      let data = fatPattern(seed, size)
      var at = 0
      while at < data.count {
        let n = min(1 << 20, data.count - at)
        try v.write(&file, offset: UInt64(at), Array(data[at..<(at + n)]), now: fatNow())
        at += n
      }
    case "mkdir":
      guard args.count == 3 else { fail(usage) }
      let (dir, name) = try parent(args[2])
      _ = try v.create(dir, name, directory: true, now: fatNow())
    case "rm":
      guard args.count == 3, let e = try entry(args[2]) else { fail("fat: no such file") }
      try v.remove(e)
    default:
      fail(usage)
    }
    try v.sync()
    return true
  } catch {
    complain("fat: \(error)")
    return false
  }
}

/// Bytes a test can make again without a file: byte i of seed s is (31 i + 7 s) mod 251.
func fatPattern(_ seed: Int, _ n: Int) -> [UInt8] {
  var out = [UInt8](repeating: 0, count: n)
  for i in 0..<n { out[i] = UInt8(truncatingIfNeeded: (i &* 31 &+ seed &* 7) % 251) }
  return out
}

func fileSize(_ path: String) -> UInt64? {
  var st = stat()
  return stat(path, &st) == 0 ? UInt64(st.st_size) : nil
}
