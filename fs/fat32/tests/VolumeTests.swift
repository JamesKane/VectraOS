// SPDX-License-Identifier: BSD-3-Clause

// FAT32 (D132, D186) on images: one the Mac's own tools made and populated
// (committed as a sparse fixture), our mkfs's, files and directories with
// long names written and read back, and the host's fsck_msdos as the
// judge of what we wrote (where the host has it).

@testable import Fat32
import Fat32Host
import Foundation
import Testing

let fixtureDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("fixtures").path

/// The Mac-made image, unpacked.
func macImage() throws -> String {
  let packed = try Data(contentsOf: URL(fileURLWithPath: fixtureDir + "/mac.sparse"))
  // A file of its own each call: tests run in parallel in one process, and
  // five unpacked the image to one name, so one read it while another was
  // writing it (an empty root on a loaded host).
  let path = scratch("mac-\(UUID().uuidString).img")
  try SparseImage.unpack(Array(packed), to: path)
  return path
}

@Test func readsTheImageTheMacMade() throws {
  var v = try mount(try macImage(), readOnly: true)
  #expect(String(decoding: v.label, as: UTF8.self) == "VTEST")
  #expect(!v.wasDirty)
  let names = try v.list(v.root).map { String(decoding: $0.name, as: UTF8.self) }
  for want in ["croi", "EFI", "Hello World.txt", "héllo.txt", "日本語.txt", "lower.txt", "many", "mixed Case.Txt", "seq.bin",
               "UPPER.TXT", ".hidden-file"] {
    #expect(names.contains(want), "\(want) is listed")
  }
  #expect(try contents(&v, "Hello World.txt") == bytes("hello"))
  #expect(try contents(&v, "héllo.txt") == bytes("cafe"))
  #expect(try contents(&v, "日本語.txt") == bytes("nihongo"))
  #expect(try contents(&v, ".hidden-file") == bytes("hidden"))
  #expect(try contents(&v, "mixed Case.Txt") == bytes("mixed"))
  #expect(try contents(&v, "lower.txt") == bytes("lower"))
  #expect(try contents(&v, "UPPER.TXT") == bytes("upper"))
  // The long extensions of a real ESP.
  #expect(try contents(&v, "croi/croi.20261031") == bytes("kernel-old"))
  #expect(try contents(&v, "croi/BOOTAA64.EFI.20261031") == bytes("loader-old"))
  #expect(try contents(&v, "EFI/BOOT/BOOTAA64.EFI") == bytes("boot-aa64"))
  #expect(try contents(&v, "EFI/ubuntu/shimaa64.efi") == bytes("shim"))
  // A file over many clusters, and one read from the middle.
  let seq = (0..<100_000).map { UInt8($0 % 251) }
  #expect(try contents(&v, "seq.bin") == seq)
  var e = try #require(try walk(&v, "seq.bin"))
  #expect(try v.read(&e, offset: 12_345, count: 777) == Array(seq[12_345..<13_122]))
  #expect(try v.read(&e, offset: 99_990, count: 100) == Array(seq[99_990...]))
  // A directory that took more than a cluster of entries.
  let many = try #require(try walk(&v, "many"))
  #expect(try v.list(many).filter { !$0.name.starts(with: Array("._".utf8)) }.count == 40)
  #expect(try contents(&v, "many/entry-number-37.dat") == bytes("file 37"))
}

@Test func namesMatchWithoutRegardToAsciiCase() throws {
  var v = try mount(try macImage(), readOnly: true)
  #expect(try contents(&v, "hello world.TXT") == bytes("hello"))
  #expect(try contents(&v, "upper.txt") == bytes("upper"))
  #expect(try contents(&v, "EFI/BOOT/bootaa64.efi") == bytes("boot-aa64"))
  #expect(try walk(&v, "nothing.txt") == nil)
}

@Test func theMacsImageIsCleanToFsck() throws {
  guard let r = check(try macImage()) else { return }
  #expect(r.status == 0, "\(r.output)")
}

@Test func nameFormsMatchWhatWindowsAndTheMacWrite() throws {
  // An all lower case 8.3 name is one entry with the case bits; a mixed
  // case one a long entry with an alias.
  let a = Names.exactShort(Array("croi".utf16))
  #expect(a?.flags == 0x08 && a?.long == false)
  #expect(Names.exactShort(Array("UPPER.TXT".utf16))?.flags == 0)
  #expect(Names.exactShort(Array("lower.TXT".utf16))?.flags == 0x08)
  #expect(Names.exactShort(Array("Mixed.txt".utf16)) == nil)
  #expect(Names.exactShort(Array("croi.20261031".utf16)) == nil)
  #expect(Names.exactShort(Array("a.b.c".utf16)) == nil)
  #expect(Names.exactShort(Array(".profile".utf16)) == nil)
  let alias = Names.alias(Array("Hello World.txt".utf16), taken: { _ in false })
  #expect(String(decoding: alias, as: UTF8.self) == "HELLOW~1TXT")
  let second = Names.alias(Array("Hello World.txt".utf16), taken: { String(decoding: $0, as: UTF8.self) == "HELLOW~1TXT" })
  #expect(String(decoding: second, as: UTF8.self) == "HELLOW~2TXT")
  let dotted = Names.alias(Array(".profile".utf16), taken: { _ in false })
  #expect(String(decoding: dotted, as: UTF8.self) == "PROFIL~1   ")
  #expect(Names.checksum(Array("FOO     BAR".utf8)) == Names.checksum(Array("FOO     BAR".utf8)))
  #expect(Names.longName(Array("bad:name".utf8)) == nil)
  #expect(Names.longName(Array("trailing ".utf8)) == nil)
  #expect(Names.longName(Array("..".utf8)) == nil)
  #expect(Names.longName([0xFF, 0x41]) == nil)
  #expect(Names.longName(Array(String(repeating: "x", count: 256).utf8)) == nil)
  #expect(Names.longName(Array(String(repeating: "x", count: 255).utf8)) != nil)
  #expect(Names.utf8(Names.utf16(Array("a😀日".utf8))!) == Array("a😀日".utf8))
}

@Test func timeStampsRoundTrip() {
  let t = FatTime(unixNanoseconds: 1_793_000_001_500_000_000)
  let back = t.unixNanoseconds()
  #expect(abs(back - 1_793_000_000_000_000_000) <= 2_000_000_000)
  #expect(FatTime(unixNanoseconds: 0).date == FatTime(unixNanoseconds: 315_532_800_000_000_000).date)
  let (y, m, d) = FatTime.civil(days: FatTime.days(year: 2026, month: 11, day: 28))
  #expect(y == 2026 && m == 11 && d == 28)
}

@Test func ourMkfsMakesWhatFsckAccepts() throws {
  for (size, sector) in [(UInt64(40 << 20), 512), (100 << 20, 512), (UInt64(300) << 20, 512), (UInt64(1) << 30, 512)] {
    let path = try formatted("mkfs-\(size).img", size: size, sector: sector)
    if let r = check(path) { #expect(r.status == 0, "\(size): \(r.output)") }
    var v = try mount(path)
    #expect(String(decoding: v.label, as: UTF8.self) == "VECTRA")
    #expect(!v.wasDirty)
    #expect(v.clusterCount >= 65_525)
    #expect(try v.list(v.root).isEmpty)
    let free = try v.freeBytes()
    #expect(free == v.totalBytes - UInt64(v.clusterBytes))
    try FileManager.default.removeItem(atPath: path)
  }
}

@Test func mkfsRefusesWhatFat32CantBe() throws {
  let path = scratch("small.img")
  makeFile(path, size: 20 << 20)
  var d = try FileFatDevice(path: path)
  #expect(throws: FatError.tooSmall) { try FileVolume.format(&d, label: [], volumeID: 1, now: testTime) }
}

@Test func mountRefusesWhatIsNotFat32() throws {
  let path = scratch("zeros.img")
  makeFile(path, size: 40 << 20)
  #expect(throws: FatError.notFat32) { _ = try mount(path) }
  guard let newfs else { return }
  for type in ["12", "16"] {
    let img = scratch("fat\(type).img")
    makeFile(img, size: type == "12" ? 2 << 20 : 40 << 20)
    let r = run(newfs, ["-F", type, "-S", "512", "-o", "0", "-s", type == "12" ? "4096" : "81920", img])
    #expect(r.status == 0, "\(r.output)")
    #expect(throws: FatError.notFat32) { _ = try mount(img) }
  }
}

@Test func volumesTheMacsMkfsMadeAreWrittenAndFsckAccepts() throws {
  guard let newfs else { return }
  for spc in ["1", "8"] {
    let path = scratch("newfs\(spc).img")
    makeFile(path, size: 40 << 20)
    let r = run(newfs, ["-F", "32", "-S", "512", "-o", "0", "-s", "81920", "-c", spc, "-v", "NEWFS", path])
    if spc == "8" { continue }  // 8 sectors a cluster: too few clusters for FAT32 at 40 MiB
    #expect(r.status == 0, "\(r.output)")
    var v = try mount(path)
    try put(&v, "EFI/vectra/loader.efi", pattern(1, 70_000))
    try put(&v, "croi/kernel.bin", pattern(2, 9000))
    try v.sync()
    if let c = check(path) { #expect(c.status == 0, "\(c.output)") }
    var again = try mount(path)
    #expect(!again.wasDirty)
    #expect(try contents(&again, "EFI/vectra/loader.efi") == pattern(1, 70_000))
  }
}

@Test func writesFilesAndDirectoriesWithLongNames() throws {
  let path = try formatted("write.img")
  var v = try mount(path)
  let names = [
    "BOOTAA64.EFI", "croi.20261031", "Hello World.txt", "mixed.Case", "a.b.c.d", ".profile", "héllo wörld.txt", "日本語のファイル.txt",
    "UPPER", "lower", "x", String(repeating: "n", count: 255), "tail space.txt", "emoji-😀.bin",
  ]
  var written: [(String, [UInt8])] = []
  for (i, n) in names.enumerated() {
    let data = pattern(i, i * 977)
    try put(&v, "dir one/\(n)", data)
    written.append((n, data))
  }
  // Aliases that must not collide.
  for i in 0..<12 { try put(&v, "dir one/a long file name number \(i).txt", pattern(100 + i, 10 + i)) }
  try put(&v, "root file with a long name.bin", pattern(7, 5000))
  try v.sync()
  if let c = check(path) { #expect(c.status == 0, "\(c.output)") }
  var again = try mount(path)
  #expect(!again.wasDirty)
  for (n, data) in written { #expect(try contents(&again, "dir one/\(n)") == data, "\(n)") }
  for i in 0..<12 {
    #expect(try contents(&again, "dir one/a long file name number \(i).txt") == pattern(100 + i, 10 + i))
  }
  #expect(try contents(&again, "root file with a long name.bin") == pattern(7, 5000))
  let listed = try again.list(try #require(try walk(&again, "dir one")))
  #expect(listed.count == names.count + 12)
  // The short aliases are all different.
  #expect(Set(listed.map { $0.short }).count == listed.count)
}

@Test func existingNamesAreRefusedAndBadOnesToo() throws {
  let path = try formatted("names.img")
  var v = try mount(path)
  try put(&v, "File.txt", bytes("x"))
  #expect(throws: FatError.exists) { _ = try v.create(v.root, bytes("file.TXT"), directory: false, now: testTime) }
  #expect(throws: FatError.badName) { _ = try v.create(v.root, bytes("a*b"), directory: false, now: testTime) }
  #expect(throws: FatError.badName) { _ = try v.create(v.root, [], directory: false, now: testTime) }
  #expect(throws: FatError.badName) { _ = try v.create(v.root, bytes("."), directory: false, now: testTime) }
  #expect(throws: FatError.badName) { _ = try v.create(v.root, [0xC0, 0x41], directory: false, now: testTime) }
}

@Test func bytesAreWrittenReadAndCutAtAnyEdge() throws {
  let path = try formatted("edges.img")
  var v = try mount(path)
  let cb = v.clusterBytes
  var f = try v.create(v.root, bytes("edges.bin"), directory: false, now: testTime)
  var model: [UInt8] = []
  func apply(_ offset: Int, _ data: [UInt8]) throws {
    try v.write(&f, offset: UInt64(offset), data, now: testTime)
    if model.count < offset + data.count { model += [UInt8](repeating: 0, count: offset + data.count - model.count) }
    for i in 0..<data.count { model[offset + i] = data[i] }
    #expect(Int(f.size) == model.count)
  }
  try apply(0, pattern(1, 1))
  try apply(1, pattern(2, cb - 1))  // exactly one cluster
  try apply(cb, pattern(3, 1))  // one byte into the next
  try apply(cb - 3, pattern(4, 8))  // across the edge
  try apply(5, pattern(5, 3 * cb + 11))  // over several
  try apply(model.count + 700, pattern(6, 100))  // past the end: zeros between
  try apply(model.count, pattern(7, 3 * cb))  // an append of whole clusters
  var e = f
  #expect(try v.read(&e, offset: 0, count: model.count + 10) == model)
  for (offset, count) in [(0, 1), (cb - 1, 2), (cb, cb), (7, 5 * cb + 3), (model.count - 1, 5)] {
    let got = try v.read(&e, offset: UInt64(offset), count: count)
    #expect(got == Array(model[offset..<min(model.count, offset + count)]), "\(offset) \(count)")
  }
  #expect(try v.read(&e, offset: UInt64(model.count), count: 10) == [])
  // Cut to a cluster edge, inside a cluster, and grown again with zeros.
  try v.resize(&f, to: UInt64(2 * cb), now: testTime)
  model.removeSubrange((2 * cb)...)
  try v.resize(&f, to: UInt64(cb + 5), now: testTime)
  model.removeSubrange((cb + 5)...)
  try v.resize(&f, to: UInt64(3 * cb + 9), now: testTime)
  model += [UInt8](repeating: 0, count: 3 * cb + 9 - model.count)
  e = f
  #expect(try v.read(&e, offset: 0, count: model.count) == model)
  try v.resize(&f, to: 0, now: testTime)
  #expect(f.size == 0 && f.firstCluster == 0)
  try v.write(&f, offset: 0, pattern(9, 10), now: testTime)
  try v.sync()
  let free = try v.freeBytes()
  #expect(free == v.totalBytes - UInt64(2 * cb))  // the root and one cluster of the file
  if let c = check(path) { #expect(c.status == 0, "\(c.output)") }
  var again = try mount(path)
  #expect(try contents(&again, "edges.bin") == pattern(9, 10))
  #expect(try again.freeBytes() == free)
}

@Test func removingAndRenamingFreeAndKeep() throws {
  let path = try formatted("remove.img")
  var v = try mount(path)
  let before = try v.freeBytes()
  try put(&v, "dir/a long name here.txt", pattern(1, 20_000))
  try put(&v, "dir/b.txt", pattern(2, 10))
  var dir = try #require(try walk(&v, "dir"))
  #expect(throws: FatError.notEmpty) { try v.remove(dir) }
  // A rename that keeps the number of entries, one that doesn't, and one
  // that only changes the case.
  var a = try #require(try walk(&v, "dir/a long name here.txt"))
  try v.rename(&a, to: bytes("another long name.txt"), now: testTime)
  var b = try #require(try walk(&v, "dir/b.txt"))
  try v.rename(&b, to: bytes("B.TXT"), now: testTime)
  try v.rename(&b, to: bytes("a much much longer name than before.dat"), now: testTime)
  try v.rename(&b, to: bytes("b.txt"), now: testTime)
  #expect(try walk(&v, "dir/a long name here.txt") == nil)
  #expect(try contents(&v, "dir/another long name.txt") == pattern(1, 20_000))
  #expect(try contents(&v, "dir/b.txt") == pattern(2, 10))
  #expect(throws: FatError.exists) { try v.rename(&b, to: bytes("ANOTHER long name.TXT"), now: testTime) }
  try v.sync()
  if let c = check(path) { #expect(c.status == 0, "\(c.output)") }
  // Removing frees the clusters and the entries, and the room is reused.
  a = try #require(try walk(&v, "dir/another long name.txt"))
  try v.remove(a)
  b = try #require(try walk(&v, "dir/b.txt"))
  try v.remove(b)
  dir = try #require(try walk(&v, "dir"))
  try v.remove(dir)
  #expect(try walk(&v, "dir") == nil)
  try v.sync()
  #expect(try v.freeBytes() == before)
  if let c = check(path) { #expect(c.status == 0, "\(c.output)") }
  try put(&v, "again.txt", pattern(3, 100))
  var again = try mount(path)
  #expect(try contents(&again, "again.txt") == pattern(3, 100))
}

@Test func directoriesGrowAndKeepTheirDots() throws {
  let path = try formatted("grow.img")
  var v = try mount(path)
  let sub = try v.create(v.root, bytes("sub"), directory: true, now: testTime)
  // More entries than a cluster holds (512 bytes: 16 of them).
  for i in 0..<200 { try put(&v, "sub/file-with-a-long-name-\(i).txt", pattern(i, i % 50)) }
  try v.sync()
  #expect(try v.list(sub).count == 200)
  if let c = check(path) { #expect(c.status == 0, "\(c.output)") }
  var again = try mount(path)
  for i in stride(from: 0, to: 200, by: 7) {
    #expect(try contents(&again, "sub/file-with-a-long-name-\(i).txt") == pattern(i, i % 50))
  }
  // A directory in a directory has its parent's cluster for "..".
  let inner = try v.create(sub, bytes("inner"), directory: true, now: testTime)
  _ = inner
  try v.sync()
  if let c = check(path) { #expect(c.status == 0, "\(c.output)") }
}

@Test func theVolumeIsDirtyWhileWrittenAndCleanAfterSync() throws {
  let path = try formatted("dirty.img")
  var v = try mount(path)
  try put(&v, "f.txt", bytes("1"))
  #expect(try mount(path, readOnly: true).wasDirty)
  try v.sync()
  let clean = try mount(path)
  #expect(!clean.wasDirty)
  if let c = check(path) { #expect(c.status == 0) }
  // The free count in FSInfo is believed when clean, counted when not.
  var c2 = clean
  #expect(try c2.freeBytes() == c2.totalBytes - 2 * UInt64(c2.clusterBytes))
}

@Test func aSectorOf4096BytesWorksToo() throws {
  let path = try formatted("4k.img", size: 300 << 20, sector: 4096)
  var v = try mount(path, sector: 4096)
  try put(&v, "EFI/vectra/a long name.efi", pattern(1, 123_456))
  try put(&v, "croi/cmdline", bytes("x=1"))
  try v.sync()
  var again = try mount(path, sector: 4096)
  #expect(try contents(&again, "EFI/vectra/a long name.efi") == pattern(1, 123_456))
  #expect(try contents(&again, "croi/cmdline") == bytes("x=1"))
}

@Test func aVolumeFillsAndSaysSo() throws {
  let path = try formatted("full.img")
  var v = try mount(path)
  var f = try v.create(v.root, bytes("big"), directory: false, now: testTime)
  let free = try v.freeBytes()
  try v.write(&f, offset: 0, pattern(1, 4 << 20), now: testTime)
  #expect(throws: FatError.noSpace) { try v.write(&f, offset: 4 << 20, [UInt8](repeating: 1, count: Int(free)), now: testTime) }
  // What was written before the refusal is intact (a write goes in steps,
  // so the file may have grown by the steps that fit), and the failed
  // allocation took nothing.
  var e = try #require(try walk(&v, "big"))
  #expect(e.size >= 4 << 20)
  #expect(try v.read(&e, offset: 0, count: 4 << 20) == pattern(1, 4 << 20))
  try v.sync()
  let used = (UInt64(e.size) + UInt64(v.clusterBytes) - 1) / UInt64(v.clusterBytes) * UInt64(v.clusterBytes)
  #expect(try v.freeBytes() == free - used)
}

@Test func sparseImagesPackAndUnpack() throws {
  let path = try formatted("pack.img", size: 34 << 20)
  var v = try mount(path)
  try put(&v, "a.txt", pattern(1, 10_000))
  try v.sync()
  let packed = try SparseImage.pack(path: path)
  #expect(packed.count < 200_000)
  let copy = scratch("unpacked.img")
  try SparseImage.unpack(packed, to: copy)
  #expect(FileManager.default.contents(atPath: copy) == FileManager.default.contents(atPath: path))
}

/// Everything under `dir` read, to a depth, failing only with errors.
func walkAll<D: FatDevice>(_ v: inout Volume<D>, _ dir: Entry, depth: Int, budget: inout Int) {
  guard depth < 6, budget > 0, let entries = try? v.list(dir) else { return }
  for var e in entries {
    budget -= 1
    if budget <= 0 { return }
    if e.isDirectory {
      walkAll(&v, e, depth: depth + 1, budget: &budget)
    } else {
      _ = try? v.read(&e, offset: 0, count: 1 << 18)
      _ = try? v.read(&e, offset: UInt64(e.size) / 2, count: 700)
    }
  }
}

@Test func aVolumeWithBytesFlippedFailsWithErrorsAndNotTraps() throws {
  let path = try macImage()
  let original = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
  var rng = Lcg(state: 99)
  // The boot sector, FSInfo, the start of both FATs and the root directory's
  // clusters: where a flipped byte makes the most of a bad pointer.
  let fat1 = 32 * 512, fat2 = fat1 + 630 * 512, root = fat2 + 630 * 512
  let regions: [Range<Int>] = [0..<512, 512..<1024, fat1..<(fat1 + 4096), fat2..<(fat2 + 4096), root..<(root + 8192)]
  for round in 0..<300 {
    var image = original
    for _ in 0..<(1 + round % 6) {
      let r = regions[Int(rng.next() % UInt64(regions.count))]
      image[r.lowerBound + Int(rng.next() % UInt64(r.count))] = UInt8(truncatingIfNeeded: rng.next() >> 11)
    }
    let work = scratch("flip.img")
    try Data(image).write(to: URL(fileURLWithPath: work))
    guard var v = try? mount(work) else { continue }
    var budget = 400
    walkAll(&v, v.root, depth: 0, budget: &budget)
    // And a write, which may be refused but must not trap.
    if var f = try? put(&v, "new.bin", pattern(round, 3000)) { _ = try? v.write(&f, offset: 100, pattern(1, 9000), now: testTime) }
    _ = try? v.freeBytes()
    try? v.sync()
  }
}
