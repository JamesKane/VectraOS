// SPDX-License-Identifier: BSD-3-Clause

// The fatfs service (fatfs(4), D186) over the block class on the host: a
// disk in memory served as sd(3)'s unit, Fat32's volume on its data file
// and its ctl's flush, and Node clients of the volume's tree. What the
// service wrote is read back by Fat32 itself from the disk's bytes, as
// firmware or another system would, and the files that were there before
// are compared byte for byte.

import Fat32
import Foundation
import IPC
import Node
import Sd
import Sys
import Testing

@testable import FatFsServer

/// A disk in memory of 512-byte sectors that counts its flushes.
final class MemoryDisk: Disk, @unchecked Sendable {
  let name = "mem0"
  let sectors: UInt64
  let sectorSize = 512
  let readOnly = false
  let storage: Locked<[UInt8]>
  let flushes = Locked(0)

  init(sectors: UInt64) {
    self.sectors = sectors
    storage = Locked([UInt8](repeating: 0, count: Int(sectors) * 512))
  }

  func start(_ op: SdOp, sector: UInt64, _ data: SectorBuffer, done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    guard data.count % 512 == 0, sector + UInt64(data.count / 512) <= sectors else { return done(.invalid) }
    let at = Int(sector) * 512
    storage.withLock { s in
      s.withUnsafeMutableBytes { b in
        if op == .read {
          data.bytes.baseAddress!.copyMemory(from: b.baseAddress! + at, byteCount: data.count)
        } else {
          (b.baseAddress! + at).copyMemory(from: data.bytes.baseAddress!, byteCount: data.count)
        }
      }
    }
    done(nil)
  }

  func reset() {}

  func flush(done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    flushes.withLock { $0 += 1 }
    done(nil)
  }
}

/// Fat32's device straight on a disk's bytes, for what the test makes and
/// checks without the service.
struct DiskBytes: FatDevice {
  let disk: MemoryDisk
  var sectorSize: Int { 512 }
  var byteCount: UInt64 { UInt64(disk.sectors) * 512 }
  mutating func read(at offset: UInt64, count: Int) throws(FatError) -> [UInt8] {
    disk.storage.withLock { Array($0[Int(offset)..<(Int(offset) + count)]) }
  }
  mutating func write(at offset: UInt64, _ bytes: [UInt8]) throws(FatError) {
    disk.storage.withLock { $0.replaceSubrange(Int(offset)..<(Int(offset) + bytes.count), with: bytes) }
  }
  mutating func flush() throws(FatError) {}
}

func pattern(_ seed: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: ($0 &* 31 &+ seed &* 7) % 251) } }

let now = FatTime(unixNanoseconds: 1_793_000_000_000_000_000)

/// A volume on the disk with what other systems leave on an ESP.
func otherSystemsDisk() throws -> (MemoryDisk, [(String, [UInt8])]) {
  let disk = MemoryDisk(sectors: 70_000)
  var d = DiskBytes(disk: disk)
  try Volume<DiskBytes>.format(&d, label: Array("ESP".utf8), volumeID: 7, now: now)
  var v = try Volume(d)
  let others: [(String, [UInt8])] = [
    ("EFI/BOOT/BOOTAA64.EFI", pattern(1, 150_000)), ("EFI/FreeBSD/loader.efi", pattern(2, 70_000)),
    ("croi/croi.20261031", pattern(3, 40_000)), ("croi/BOOTAA64.EFI.20261031", pattern(4, 20_000)),
    ("Long Named Other File.txt", Array("not ours".utf8)),
  ]
  for (path, data) in others {
    var at = v.root
    let parts = path.split(separator: "/").map { Array($0.utf8) }
    for part in parts.dropLast() {
      at = try v.lookup(at, part) ?? v.create(at, part, directory: true, now: now)
    }
    var f = try v.create(at, parts.last!, directory: false, now: now)
    try v.write(&f, offset: 0, data, now: now)
  }
  try v.sync()
  return (disk, others)
}

/// The service on `disk`, its tree mounted in a namespace at /esp.
final class Running: @unchecked Sendable {
  let ns = Namespace()
  let service: FatService
  let dispatcher: IPCDispatcher
  let unitDispatcher: IPCDispatcher

  init(_ disk: MemoryDisk, writable: Bool = true) throws {
    unitDispatcher = try IPCDispatcher()
    let unit = SdUnit(disk, dispatcher: unitDispatcher)
    let ud = unitDispatcher
    _ = try Sys.Thread.spawn { try? ud.run() }.release()
    var dir = NodeIPC.NodeClient(channel: try unit.channel())
    let device = try NodeFatDevice(try dir.open("data").takeChannel(), ctl: try dir.open("ctl").takeChannel(), sectorSize: 512)
    dispatcher = try IPCDispatcher()
    service = FatService(try Volume(device, readOnly: !writable), device: "mem0", dispatcher: dispatcher, writable: writable)
    let ends = try Channel.create()
    try service.serve(ends.b, at: service.root)
    let d = dispatcher
    _ = try Sys.Thread.spawn { try? d.run() }.release()
    try ns.mount(ends.a, at: "/esp", create: writable)
  }

  deinit {
    dispatcher.stop()
    unitDispatcher.stop()
  }

  func read(_ path: String) -> [UInt8]? {
    guard var f = try? ns.open("/esp/" + path) else { return nil }
    var out: [UInt8] = []
    while let part = try? f.read(offset: UInt64(out.count), max: 32768), !part.isEmpty { out += part }
    return out
  }

  func write(_ path: String, _ data: [UInt8]) throws {
    var f = try ns.create("/esp/" + path, kind: .file)
    var done = 0
    while done < data.count {
      let n = min(32768, data.count - done)
      #expect(try f.write(offset: UInt64(done), Array(data[done..<(done + n)])) == UInt32(n))
      done += n
    }
  }

  func names(_ dir: String) -> [String] { ((try? ns.list("/esp/" + dir)) ?? []).map(\.name) }
}

/// Fat32's own reading of `disk`'s bytes.
func contents(_ disk: MemoryDisk, _ path: String) throws -> [UInt8]? {
  var v = try Volume(DiskBytes(disk: disk))
  var at = v.root
  for part in path.split(separator: "/") {
    guard let e = try v.lookup(at, Array(part.utf8)) else { return nil }
    at = e
  }
  return try v.read(&at, offset: 0, count: Int(at.size))
}

@Test func theServiceAddsToAVolumeWithoutTouchingWhatWasThere() throws {
  let (disk, others) = try otherSystemsDisk()
  let r = try Running(disk)
  for (path, data) in others { #expect(r.read(path) == data, "\(path)") }
  #expect(r.names("").contains("EFI") && r.names("").contains("croi"))
  #expect(r.names("croi").count == 2)
  #expect(r.read("efi/boot/BOOTAA64.efi") == others[0].1)

  _ = try r.ns.create("/esp/EFI/vectra", kind: .directory)
  let loader = pattern(5, 200_000), kernel = pattern(6, 300_000)
  try r.write("EFI/vectra/BOOTAA64.EFI", loader)
  try r.write("croi/kernel.bin", kernel)
  try r.write("croi/A Long Name With Spaces.txt", Array("long".utf8))
  #expect(r.read("EFI/vectra/BOOTAA64.EFI") == loader)
  #expect(r.names("croi").count == 4)
  #expect(r.names("EFI").count == 3)  // BOOT, FreeBSD and vectra

  // Refusals: a name there, a name FAT can't hold, a directory with entries, the root.
  #expect(throws: (any Error).self) { _ = try r.ns.create("/esp/croi/KERNEL.BIN", kind: .file) }
  #expect(throws: (any Error).self) { _ = try r.ns.create("/esp/croi/bad:name", kind: .file) }
  var croi = try r.ns.open("/esp/croi")
  #expect(throws: (any Error).self) { try croi.remove() }

  // A rename to a longer name, a cut, a removal.
  _ = try r.ns.create("/esp/scratch.tmp", kind: .file)
  try r.write("scratch2.tmp", pattern(8, 5000))
  try r.ns.wstat("/esp/scratch2.tmp", NodeIPC.Wstat(name: "a scratch file with a long name.tmp"))
  #expect(r.read("A SCRATCH FILE WITH A LONG NAME.TMP") == pattern(8, 5000))
  try r.ns.wstat("/esp/a scratch file with a long name.tmp", NodeIPC.Wstat(size: 100))
  #expect(r.read("a scratch file with a long name.tmp") == Array(pattern(8, 5000)[0..<100]))
  try r.ns.wstat("/esp/a scratch file with a long name.tmp", NodeIPC.Wstat(size: 300))
  #expect(r.read("a scratch file with a long name.tmp")!.count == 300)
  var scratch = try r.ns.open("/esp/a scratch file with a long name.tmp")
  try scratch.remove()
  var empty = try r.ns.open("/esp/scratch.tmp")
  try empty.remove()
  #expect(r.names("") .contains { $0.hasPrefix("a scratch") || $0.hasPrefix("scratch") } == false)

  // The status says how the volume is; a batch that wrote is synced.
  let status = r.service.status
  #expect(status.contains("mounted clean") && status.contains("read-write") && status.contains("volume ESP"))
  #expect(disk.flushes.withLock { $0 } > 10)

  // Read as another system would, from the disk's bytes: whole, and clean.
  for (path, data) in others { #expect(try contents(disk, path) == data, "\(path)") }
  #expect(try contents(disk, "EFI/vectra/BOOTAA64.EFI") == loader)
  #expect(try contents(disk, "croi/kernel.bin") == kernel)
  #expect(try contents(disk, "croi/A Long Name With Spaces.txt") == Array("long".utf8))
  #expect(try !Volume(DiskBytes(disk: disk)).wasDirty)
}

@Test func twoChannelsOnAFileSeeEachOthersWrites() throws {
  let (disk, _) = try otherSystemsDisk()
  let r = try Running(disk)
  var a = try r.ns.create("/esp/shared.bin", kind: .file)
  var b = try r.ns.open("/esp/shared.bin")
  _ = try a.write(offset: 0, pattern(1, 1000))
  #expect(try b.stat(fields: NodeIPC.Fields.size).size == 1000)
  _ = try b.write(offset: 1000, pattern(2, 700))
  #expect(try a.stat(fields: NodeIPC.Fields.size).size == 1700)
  #expect(try a.read(offset: 900, max: 200) == Array((pattern(1, 1000) + pattern(2, 700))[900..<1100]))
  // A write past the end makes the gap zeros.
  _ = try a.write(offset: 5000, [1, 2, 3])
  #expect(try b.read(offset: 1700, max: 4000) == [UInt8](repeating: 0, count: 3300) + [1, 2, 3])
}

@Test func aReadOnlyServiceChangesNothing() throws {
  let (disk, others) = try otherSystemsDisk()
  let before = disk.storage.withLock { $0 }
  let r = try Running(disk, writable: false)
  for (path, data) in others { #expect(r.read(path) == data) }
  #expect(throws: (any Error).self) { _ = try r.ns.create("/esp/new.txt", kind: .file) }
  var f = try r.ns.open("/esp/croi/croi.20261031")
  #expect(throws: (any Error).self) { _ = try f.write(offset: 0, [1]) }
  #expect(throws: (any Error).self) { try f.remove() }
  #expect(disk.storage.withLock { $0 } == before)
}

@Test func aListingIsPagedAndKeepsNamesAsMade() throws {
  let (disk, _) = try otherSystemsDisk()
  let r = try Running(disk)
  for i in 0..<300 { _ = try r.ns.create("/esp/file number \(i) with a long name.dat", kind: .file) }
  var root = try r.ns.open("/esp")
  let listed = try root.list(fields: NodeIPC.Fields.all)
  #expect(listed.count == 300 + 3)  // EFI, croi, Long Named Other File.txt
  #expect(Set(listed.map(\.name)).count == listed.count)
  #expect(listed.contains { $0.name == "file number 299 with a long name.dat" })
  let st = try r.ns.list("/esp/croi").first { $0.name == "croi.20261031" }
  #expect(st?.size == 40_000 && st?.qid.kind == .file)
}

/// ".." is no name on the wire (node(5)): a channel to a directory
/// reaches nothing above it.
@Test func aDirectoryRefusesDotDot() throws {
  let (disk, _) = try otherSystemsDisk()
  let r = try Running(disk)
  var efi = try r.ns.open("/esp/EFI")
  var refused: NodeIPC.NodeError? = nil
  do throws(NodeIPC.NodeClient.Failure) {
    _ = try efi.run([.walk(names: [".."])])
  } catch {
    if case .remote(let e) = error { refused = e }
  }
  #expect(refused == .badName)
}
