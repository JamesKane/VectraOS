// SPDX-License-Identifier: BSD-3-Clause

// The partition table, made and edited (D185): a new table as UEFI has it,
// at either sector size; free space; a partition made, deleted and renamed
// with every other entry's bytes kept; what the table refuses; and sd(3)'s
// `reread`, refused while a partition is open.

import Foundation
import IPC
import Node
@testable import Sd
import Sys
import Testing

/// `writes`, put into a disk image.
func apply(_ writes: [(offset: UInt64, bytes: [UInt8])], to image: inout [UInt8]) {
  for w in writes { image.replaceSubrange(Int(w.offset)..<(Int(w.offset) + w.bytes.count), with: w.bytes) }
}

func table(of image: [UInt8], sectorSize: Int = 512) -> GPT.Table? {
  GPT.Table.read(sectorSize: sectorSize, sectors: UInt64(image.count / sectorSize)) { sector, count in
    let at = Int(sector) * sectorSize
    return at + count * sectorSize <= image.count ? Array(image[at..<(at + count * sectorSize)]) : nil
  }
}

/// `n` MiB, in sectors.
func mib(_ n: UInt64, _ sectorSize: Int = 512) -> UInt64 { n << 20 / UInt64(sectorSize) }

/// Another system's disk of 128 MiB: three partitions of types that aren't
/// ours (an EFI one, a basic data one and a UFS one), each with unique GUIDs
/// of its own, bytes written all through them, attributes set on two, and
/// free space after them.
func foreignImage(sectorSize: Int = 512) throws -> [UInt8] {
  let sectors = (128 << 20) / UInt64(sectorSize)
  var n: UInt8 = 0
  let basic = GPT.guid("ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")!
  let ufs = GPT.guid("516e7cb6-6ecf-11d6-8ff8-00022d09712b")!
  var image = [UInt8](repeating: 0, count: Int(sectors) * sectorSize)
  apply(try GPT.table([GPT.Partition(name: "EFI System", sectors: mib(16, sectorSize), type: GPT.efiType),
                       GPT.Partition(name: "Basic data", sectors: mib(32, sectorSize), type: basic),
                       GPT.Partition(name: "freebsd-ufs", sectors: mib(16, sectorSize), type: ufs)],
                      sectors: sectors, sectorSize: sectorSize) {
    n += 1
    return [UInt8](repeating: n, count: 16)
  }, to: &image)
  for (i, e) in table(of: image, sectorSize: sectorSize)!.used.enumerated() {
    for b in Int(e.first) * sectorSize..<(Int(e.last) + 1) * sectorSize { image[b] = UInt8(0xA0 + i) }
  }
  // Attributes, which the table keeps: set in both copies of the entries, their checksums made again.
  let t = table(of: image, sectorSize: sectorSize)!
  for at in [t.entriesAt, t.backupEntriesAt] {
    image[Int(at) * sectorSize + 48] = 0x01
    image[Int(at) * sectorSize + 128 + 48 + 7] = 0x80
  }
  let crc = GPT.crc32(Array(image[(Int(t.entriesAt) * sectorSize)..<(Int(t.entriesAt) * sectorSize + 16384)]))
  for header in [1, Int(sectors) - 1] {
    let h = header * sectorSize
    GPT.put(&image, h + 88, UInt64(crc), 4)
    GPT.put(&image, h + 16, 0, 4)
    GPT.put(&image, h + 16, UInt64(GPT.crc32(Array(image[h..<(h + 92)]))), 4)
  }
  return image
}

@Test func aNewTableIsWhatUEFIHasAtEitherSectorSize() throws {
  for sectorSize in [512, 4096] {
    var n: UInt8 = 0
    let sectors = (64 << 20) / UInt64(sectorSize)
    let writes = try GPT.table([GPT.Partition(name: "esp", sectors: mib(8, sectorSize), type: GPT.efiType),
                                GPT.Partition(name: "taisce", sectors: nil)], sectors: sectors, sectorSize: sectorSize) {
      n += 1
      return [UInt8](repeating: n, count: 16)
    }
    var disk = [UInt8](repeating: 0, count: Int(sectors) * sectorSize)
    apply(writes, to: &disk)
    #expect(disk[510] == 0x55 && disk[511] == 0xAA && disk[446 + 4] == 0xEE)
    let tableSectors = UInt64(16384 / sectorSize)
    let last = sectors - 1
    let t = try #require(table(of: disk, sectorSize: sectorSize))
    #expect(t.entriesAt == 2 && t.backupEntriesAt == last - tableSectors)
    #expect(t.firstUsable == 2 + tableSectors && t.lastUsable == last - tableSectors - 1)
    #expect(t.used.map(\.name) == ["esp", "taisce"])
    #expect(t.used[0].type == GPT.efiType && t.used[1].type == GPT.taisceType)
    #expect(t.used[0].first == mib(1, sectorSize) && t.used[1].first == mib(1, sectorSize) + mib(8, sectorSize))
    #expect(t.used[1].last == t.lastUsable)
    // The backup: its header at the last sector, pointing back, its entries the primary's.
    let h = Int(last) * sectorSize
    #expect(Array(disk[h..<(h + 8)]) == Array("EFI PART".utf8))
    #expect(GPT.le(disk, h + 24, 8) == last && GPT.le(disk, h + 32, 8) == 1)
    #expect(GPT.le(disk, h + 72, 8) == t.backupEntriesAt)
    var header = Array(disk[h..<(h + 92)])
    let crc = UInt32(GPT.le(header, 16, 4))
    header.replaceSubrange(16..<20, with: [0, 0, 0, 0])
    #expect(GPT.crc32(header) == crc)
    let backup = Array(disk[(Int(t.backupEntriesAt) * sectorSize)..<(Int(last) * sectorSize)])
    #expect(GPT.crc32(backup[0..<16384]) == UInt32(GPT.le(disk, h + 88, 4)))
    #expect(backup == Array(disk[(2 * sectorSize)..<((2 + Int(tableSectors)) * sectorSize)]))
  }
  #expect(GPT.crc32(Array("123456789".utf8)) == 0xCBF4_3926)
  #expect(throws: GPT.Failure.self) {
    try GPT.layout([GPT.Partition(name: String(repeating: "x", count: 37), sectors: 8)], sectors: 131072)
  }
  #expect(throws: GPT.Failure.self) {
    try GPT.layout([GPT.Partition(name: "a", sectors: nil), GPT.Partition(name: "b", sectors: nil)], sectors: 131072)
  }
  #expect(throws: GPT.Failure.self) { try GPT.layout([], sectors: 2000) }
}

@Test func guidsAreTextAsTheTableStoresThem() throws {
  #expect(GPT.guid("4b7e1c5a-3d0e-9a4f-8c21-560bd739e412") == GPT.taisceType)
  #expect(GPT.guid("C12A7328-F81F-11D2-BA4B-00A0C93EC93B") == GPT.efiType)
  #expect(GPT.text(guid: GPT.taisceType) == "4b7e1c5a-3d0e-9a4f-8c21-560bd739e412")
  #expect(GPT.guid("4b7e1c5a-3d0e-9a4f-8c21-560bd739e41") == nil)
  #expect(GPT.guid("4b7e1c5a-3d0e-9a4f-8c21-560bd739e41g") == nil)
  #expect(GPT.type(named: "esp") == GPT.efiType && GPT.type(named: "taisce") == GPT.taisceType)
  #expect(GPT.type(named: "nonsense") == nil)
  #expect(GPT.name(ofType: GPT.efiType) == "esp")
  let random = GPT.random(from: [UInt8](repeating: 0xFF, count: 16))
  #expect(random[6] >> 4 == 4 && random[8] >> 6 == 2)
}

@Test func freeSpaceIsWhatNoEntryCovers() throws {
  for sectorSize in [512, 4096] {
    var image = try foreignImage(sectorSize: sectorSize)
    var t = try #require(table(of: image, sectorSize: sectorSize))
    let one = mib(1, sectorSize)
    // The three, back to back from 1 MiB: free space is after them only.
    #expect(t.free() == [GPT.Extent(first: one + mib(64, sectorSize), last: t.lastUsable)])
    // Delete the middle: a hole there, and the rest.
    try t.delete("Basic data")
    #expect(t.free() == [GPT.Extent(first: one + mib(16, sectorSize), last: one + mib(48, sectorSize) - 1),
                         GPT.Extent(first: one + mib(64, sectorSize), last: t.lastUsable)])
    apply(t.writes().flatMap { $0 }, to: &image)
    #expect(try #require(table(of: image, sectorSize: sectorSize)).free().count == 2)
  }
}

@Test func aPartitionIsMadeInFreeSpaceAndNothingElseChanges() throws {
  for sectorSize in [512, 4096] {
    var image = try foreignImage(sectorSize: sectorSize)
    let before = image
    var t = try #require(table(of: image, sectorSize: sectorSize))
    let entriesBefore = t.used
    let new = try t.create(name: "taisce", type: GPT.taisceType, sectors: nil, guid: [UInt8](repeating: 0x77, count: 16))
    let one = mib(1, sectorSize)
    #expect(new.first == one + mib(64, sectorSize) && new.last == t.lastUsable && new.index == 3)
    let writes = t.writes().flatMap { $0 }
    // Only the table's sectors are written, not one of a partition's.
    let first = Int(t.firstUsable) * sectorSize, end = (Int(t.lastUsable) + 1) * sectorSize
    for w in writes { #expect(Int(w.offset) + w.bytes.count <= first || Int(w.offset) >= end) }
    apply(writes, to: &image)
    // Every byte between the tables is as it was.
    #expect(Array(before[first..<end]) == Array(image[first..<end]))
    let after = try #require(table(of: image, sectorSize: sectorSize))
    #expect(after.used.count == 4 && after.used.last == new)
    // The entries it didn't change, byte for byte: types, unique GUIDs and attributes.
    for e in entriesBefore { #expect(after.entry(e.index) == e) }
    #expect(entriesBefore[0].attributes == 1 && entriesBefore[1].attributes == 0x8000_0000_0000_0000)
    let raw = { (img: [UInt8], at: UInt64) in Array(img[(Int(at) * sectorSize)..<(Int(at) * sectorSize + 3 * 128)]) }
    #expect(raw(image, after.entriesAt) == raw(before, after.entriesAt))
    #expect(raw(image, after.backupEntriesAt) == raw(before, after.entriesAt))
    // The backup header at the disk's end points back, at its entries.
    let last = image.count - sectorSize
    #expect(GPT.le(image, last + 24, 8) == UInt64(image.count / sectorSize - 1) && GPT.le(image, last + 32, 8) == 1)
    #expect(GPT.le(image, last + 72, 8) == after.backupEntriesAt)
    #expect(UInt32(GPT.le(image, last + 88, 4)) == UInt32(GPT.le(image, sectorSize + 88, 4)))
    // The checksums are right: a flipped bit in the entries has the backup
    // read in the primary's place, and one in both is no table.
    var bad = image
    bad[Int(after.entriesAt) * sectorSize + 3 * 128 + 33] ^= 1
    #expect(table(of: bad, sectorSize: sectorSize)?.fromBackup == true)
    bad[Int(after.backupEntriesAt) * sectorSize + 3 * 128 + 33] ^= 1
    #expect(table(of: bad, sectorSize: sectorSize) == nil)
    // The disk's GUID and the protective MBR stay as they were.
    #expect(after.diskGUID == t.diskGUID && Array(image[0..<sectorSize]) == Array(before[0..<sectorSize]))
  }
}

@Test func aSizeTakesTheFirstFreeRunThatHoldsIt() throws {
  var image = try foreignImage()
  var t = try #require(table(of: image))
  try t.delete("Basic data")
  let a = try t.create(name: "a", type: GPT.taisceType, sectors: mib(8), guid: [UInt8](repeating: 1, count: 16))
  #expect(a.first == mib(17) && a.last == mib(25) - 1 && a.index == 1)  // the hole, from its start; its slot
  let b = try t.create(name: "b", type: GPT.efiType, sectors: mib(30), guid: [UInt8](repeating: 2, count: 16))
  #expect(b.first == mib(65))  // 30 MiB don't fit in the 24 MiB the hole has left
  let c = try t.create(name: "c", type: GPT.taisceType, sectors: nil, guid: [UInt8](repeating: 3, count: 16))
  #expect(c.first == mib(65 + 30) && c.last == t.lastUsable)  // the rest of the largest run
  apply(t.writes().flatMap { $0 }, to: &image)
  #expect(try #require(table(of: image)).used.map(\.name) == ["EFI System", "a", "freebsd-ufs", "b", "c"])
}

@Test func aTableRefusesWhatWouldOverlapDoNotFitOrRepeat() throws {
  var t = try #require(table(of: try foreignImage()))
  let g = [UInt8](repeating: 9, count: 16)
  // Over an existing partition, from inside one, or past the end of the free run.
  #expect(throws: GPT.Failure.self) { try t.create(name: "x", type: GPT.taisceType, sectors: 100, at: mib(1) + 5, guid: g) }
  #expect(throws: GPT.Failure.self) { try t.create(name: "x", type: GPT.taisceType, sectors: 100, at: mib(1), guid: g) }
  #expect(throws: GPT.Failure.self) {
    try t.create(name: "x", type: GPT.taisceType, sectors: mib(80), at: mib(65), guid: g)
  }
  try t.delete("Basic data")
  #expect(throws: GPT.Failure.self) {  // the hole is 32 MiB; this runs 1 sector over into the next partition
    try t.create(name: "x", type: GPT.taisceType, sectors: mib(32) + 1, at: mib(17), guid: g)
  }
  #expect(throws: GPT.Failure.self) { try t.create(name: "x", type: GPT.taisceType, sectors: mib(100), guid: g) }
  #expect(throws: GPT.Failure.self) { try t.create(name: "EFI System", type: GPT.taisceType, sectors: 2048, guid: g) }
  #expect(throws: GPT.Failure.self) { try t.create(name: "", type: GPT.taisceType, sectors: 2048, guid: g) }
  #expect(throws: GPT.Failure.self) { try t.create(name: "data", type: GPT.taisceType, sectors: 2048, guid: g) }
  #expect(throws: GPT.Failure.self) { try t.create(name: "a/b", type: GPT.taisceType, sectors: 2048, guid: g) }
  #expect(throws: GPT.Failure.self) {
    try t.create(name: String(repeating: "n", count: 37), type: GPT.taisceType, sectors: 2048, guid: g)
  }
  #expect(throws: GPT.Failure.self) {
    try t.create(name: "x", type: [UInt8](repeating: 0, count: 16), sectors: 2048, guid: g)
  }
  #expect(throws: GPT.Failure.self) { try t.delete("nothing") }
  #expect(throws: GPT.Failure.self) { try t.rename("freebsd-ufs", to: "EFI System") }
  // Nothing of that changed the table: the one delete did.
  #expect(t.used.map(\.name) == ["EFI System", "freebsd-ufs"])
}

@Test func aFullTableTakesNoMore() throws {
  // 128 entries of 1 MiB on a disk of 200 MiB: all 128 made, a 129th refused.
  var image = [UInt8](repeating: 0, count: 200 << 20)
  apply(try GPT.table([GPT.Partition(name: "first", sectors: 2048)], sectors: UInt64(image.count / 512)) {
    [UInt8](repeating: 5, count: 16)
  }, to: &image)
  var t = try #require(table(of: image))
  for i in 1..<128 {
    try t.create(name: "p\(i)", type: GPT.taisceType, sectors: 2048, guid: [UInt8](repeating: UInt8(i), count: 16))
  }
  #expect(t.used.count == 128)
  let more = [UInt8](repeating: 0xEE, count: 16)
  #expect(throws: GPT.Failure.self) { try t.create(name: "more", type: GPT.taisceType, sectors: 2048, guid: more) }
  try t.delete("p77")
  try t.create(name: "more", type: GPT.taisceType, sectors: 2048, guid: more)
  apply(t.writes().flatMap { $0 }, to: &image)
  #expect(try #require(table(of: image)).used.count == 128)
}

@Test func aPartitionIsDeletedRenamedOrFoundByNumber() throws {
  var image = try foreignImage()
  var t = try #require(table(of: image))
  let ufs = t.entry(2)!
  try t.rename("#3", to: "bsd")
  #expect(t.entry(2) == GPT.Entry(index: 2, type: ufs.type, unique: ufs.unique, first: ufs.first, last: ufs.last,
                                  attributes: ufs.attributes, name: "bsd"))
  try t.delete("#2")
  apply(t.writes().flatMap { $0 }, to: &image)
  let after = try #require(table(of: image))
  #expect(after.used.map(\.name) == ["EFI System", "bsd"])
  #expect(throws: GPT.Failure.self) { try after.find("#2") }
  #expect(throws: GPT.Failure.self) { try after.find("#0") }
  #expect(throws: GPT.Failure.self) { try after.find("#x") }
  // A name made twice is refused; its number finds a partition whatever its name.
  var again = after
  #expect(throws: GPT.Failure.self) { try again.rename("bsd", to: "EFI System") }
  #expect(try again.find("#3").name == "bsd")
}

@Test func aTableWhoseBackupIsNotAtTheEndIsNotEdited() throws {
  var image = try foreignImage()
  image.append(contentsOf: [UInt8](repeating: 0, count: 8 << 20))  // the disk grew; the backup stayed
  var t = try #require(table(of: image))
  #expect(t.backupEntriesAt == 0)
  let g = [UInt8](repeating: 1, count: 16)
  #expect(throws: GPT.Failure.self) { try t.create(name: "x", type: GPT.taisceType, sectors: 2048, guid: g) }
  #expect(throws: GPT.Failure.self) { try t.delete("EFI System") }
  #expect(throws: GPT.Failure.self) { try t.rename("EFI System", to: "y") }
}

@Test func aNameOutsideTheBasicPlaneIsWritten() throws {
  var image = try foreignImage()
  var t = try #require(table(of: image))
  try t.create(name: "Ünï😀", type: GPT.taisceType, sectors: 2048, guid: [UInt8](repeating: 1, count: 16))
  apply(t.writes().flatMap { $0 }, to: &image)
  #expect(try #require(table(of: image)).entry(3)?.name == "Ünï😀")
}

// MARK: ctl re-reads the table

@Test func ctlRereadsTheTableAndRefusesWhileAPartitionIsOpen() throws {
  let disk = RecordedDisk(sectors: 262144)
  let image = try foreignImage()
  disk.storage.withLock { s in s.replaceSubrange(0..<image.count, with: image) }
  let s = try Served(disk)
  #expect(try s.names() == ["ctl", "data", "EFI_System", "Basic_data", "freebsd-ufs"])
  var t = try #require(table(of: image))
  try t.delete("Basic data")
  try t.create(name: "taisce", type: GPT.taisceType, sectors: nil, guid: [UInt8](repeating: 3, count: 16))
  var data = try s.open("data")
  for w in t.writes().flatMap({ $0 }) { #expect(try data.write(offset: w.offset, w.bytes) == UInt32(w.bytes.count)) }
  // The table is read when asked: its writes change nothing until ctl says.
  #expect(try s.names() == ["ctl", "data", "EFI_System", "Basic_data", "freebsd-ufs"])
  var ctl = try s.open("ctl")
  // A partition open: refused, and the partitions as they were.
  do {
    var held = try s.open("EFI_System")
    _ = try held.stat(fields: 0)
    #expect(throws: (any Error).self) { try ctl.write(offset: 0, Array("reread".utf8)) }
    #expect(try s.names() == ["ctl", "data", "EFI_System", "Basic_data", "freebsd-ufs"])
  }
  // Closed, it is read again (the unit learns of a close on its dispatcher's thread).
  var done = false
  for _ in 0..<5000 where !done {
    do { _ = try ctl.write(offset: 0, Array("reread".utf8)); done = true } catch { usleep(1000) }
  }
  #expect(done)
  #expect(try s.names() == ["ctl", "data", "EFI_System", "taisce", "freebsd-ufs"])
  #expect(try ctl.readText().contains("part taisce \(mib(65)) \(t.lastUsable + 1)\n"))
  // The new partition serves, and its bytes are the disk's.
  var taisce = try s.open("taisce")
  let block = [UInt8](repeating: 0x5C, count: 4096)
  #expect(try taisce.write(offset: 0, block) == 4096)
  #expect(disk.bytes(mib(65), 4096) == block)
  _ = consume taisce
  // `data` and `ctl` open do not keep it; a table whose two copies fail
  // their checks is no table.
  disk.storage.withLock { s in
    s[512 + 16] ^= 1
    s[s.count - 512 + 16] ^= 1
  }
  var again = false
  for _ in 0..<5000 where !again {
    do { _ = try ctl.write(offset: 0, Array("reread".utf8)); again = true } catch { usleep(1000) }
  }
  #expect(again)
  #expect(try s.names() == ["ctl", "data"])
  #expect(throws: (any Error).self) { try ctl.write(offset: 0, Array("rereadx".utf8)) }
}

// MARK: Crafted and damaged tables

/// A header of a new 16 MiB table, changed by `edit` and its checksum made
/// again.
func crafted(_ image: inout [UInt8], header sector: Int, _ edit: (inout [UInt8]) -> Void) {
  var h = Array(image[(sector * 512)..<(sector * 512 + 512)])
  edit(&h)
  GPT.put(&h, 16, 0, 4)
  GPT.put(&h, 16, UInt64(GPT.crc32(h[0..<92])), 4)
  image.replaceSubrange((sector * 512)..<(sector * 512 + 512), with: h)
}

func newImage() throws -> [UInt8] {
  var image = [UInt8](repeating: 0, count: 16 << 20)
  apply(try GPT.table([GPT.Partition(name: "p", sectors: 2048)], sectors: UInt64(image.count / 512)) {
    [UInt8](repeating: 3, count: 16)
  }, to: &image)
  return image
}

/// The reader asks for no more sectors than the disk has, whatever the
/// header says its entries take (sd(3) allocates what is asked for).
@Test func anEntryArrayLargerThanTheDiskIsNotAskedFor() throws {
  var image = try newImage()
  crafted(&image, header: 1) { h in
    GPT.put(&h, 80, 1024, 4)
    GPT.put(&h, 84, 1 << 26, 4)  // 64 MiB an entry
  }
  var most = 0
  _ = GPT.Table.read(sectorSize: 512, sectors: UInt64(image.count / 512)) { sector, count in
    most = Swift.max(most, count)
    let at = Int(sector) * 512
    return count <= 64 && at + count * 512 <= image.count ? Array(image[at..<(at + count * 512)]) : nil
  }
  #expect(most <= image.count / 512, "asked for \(most) sectors")
}

/// A backup header that puts its entries at the last 64-bit sector is a
/// bad backup, not a trap.
@Test func aBackupHeadersEntrySectorDoesNotOverflow() async {
  await #expect(processExitsWith: .success) {
    var image = try newImage()
    crafted(&image, header: image.count / 512 - 1) { h in GPT.put(&h, 72, .max, 8) }
    _ = table(of: image)
  }
}

/// An entry that ends at the last 64-bit sector doesn't trap the free-space
/// walk (`disk list`, the installer).
@Test func anEntryEndingAtTheLastSectorNumberDoesNotTrap() async {
  await #expect(processExitsWith: .success) {
    var image = try newImage()
    GPT.put(&image, 2 * 512 + 40, .max, 8)
    let crc = GPT.crc32(Array(image[1024..<(1024 + 16384)]))
    crafted(&image, header: 1) { h in GPT.put(&h, 88, UInt64(crc), 4) }
    guard let t = table(of: image) else { return }
    _ = t.free()
  }
}

/// A primary that fails its checks has the backup read in its place, which
/// is not edited.
@Test func aDamagedPrimaryIsReadFromTheBackupAndNotEdited() throws {
  var image = try newImage()
  let good = table(of: image)!
  #expect(!good.fromBackup)
  image[512 + 16] ^= 1
  var t = try #require(table(of: image))
  #expect(t.fromBackup && GPT.same(t.used, good.used))
  #expect(throws: GPT.Failure.self) { try t.delete("p") }
  #expect(throws: GPT.Failure.self) {
    try t.create(name: "q", type: GPT.taisceType, sectors: 2048, guid: [UInt8](repeating: 4, count: 16))
  }
  image[image.count - 512 + 16] ^= 1
  #expect(table(of: image) == nil)
}

/// The backup copy is written and made durable before the primary: the two
/// groups `writes` gives, which `disk` flushes between.
@Test func theBackupIsItsOwnGroupOfWrites() throws {
  let t = table(of: try newImage())!
  let groups = t.writes()
  #expect(groups.count == 2)
  #expect(groups[0].allSatisfy { $0.offset >= t.backupEntriesAt * 512 })
  #expect(groups[1].allSatisfy { $0.offset < t.backupEntriesAt * 512 })
}
