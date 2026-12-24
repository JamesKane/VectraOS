// SPDX-License-Identifier: BSD-3-Clause

// The build steps CMake runs (ImageFormats does the work):
//
//   vx elf2efi IN.elf OUT.efi                 the loader as a PE32+ EFI application
//   vx mkbootfs OUT.img NAME=FILE...          a bootfs image
//   vx library-note OUT.c LIB.so...           the libraries' build IDs, as a note to link with (D124)
//   vx abi-stamp GOLDEN PROGRAM...            that each program carries the stamp of the kernel's interface (linkmap(6))

import HostSystem
import ImageFormats
import TDCrypto
import Manual
import enum Sd.GPT
import Taisce
import TaisceHost

func readBytes(_ path: String) -> [UInt8] {
  guard let data = FileManager.default.contents(atPath: path) else { fail("can't read \(path)") }
  return [UInt8](data)
}

func writeBytes(_ bytes: [UInt8], to path: String) {
  guard FileManager.default.createFile(atPath: path, contents: Data(bytes)) else { fail("can't write \(path)") }
}

func elf2efiCommand(_ args: [String]) -> Bool {
  guard args.count == 2 else { fail("usage: vx elf2efi IN.elf OUT.efi") }
  do {
    writeBytes(try elfToEfi(readBytes(args[0])), to: args[1])
  } catch {
    fail("elf2efi: \(args[0]): \(error)")
  }
  return true
}

func libraryNoteCommand(_ args: [String]) -> Bool {
  guard args.count >= 2 else { fail("usage: vx library-note OUT.c LIB.so...") }
  var libraries: [(soname: [UInt8], buildID: [UInt8])] = []
  // One Vulkan driver a program: the dynamic linker would take the first of two, silently.
  var registry: [UInt8]?
  for path in args.dropFirst() {
    do {
      let elf = readBytes(path)
      let library = try sonameAndBuildID(elf)
      libraries.append(library)
      if try definesDynamicSymbol(elf, Array(vulkanRegistrySymbol.utf8)) {
        if let registry, registry != library.soname {
          fail("library-note: two Vulkan driver registries: \(String(decoding: registry, as: UTF8.self)) and "
            + "\(String(decoding: library.soname, as: UTF8.self)) both define \(vulkanRegistrySymbol)")
        }
        registry = library.soname
      }
    } catch {
      fail("library-note: \(path): \(error)")
    }
  }
  writeBytes(Array(libraryNoteSource(libraries).utf8), to: args[0])
  return true
}

/// The stamp of the kernel's interface that the text `golden` describes: the first 64 bits of its SHA-256, as cmake/CroiUser.cmake has it.
func interfaceStamp(golden: [UInt8]) -> UInt64 { SHA256.hash(golden).prefix(8).reduce(0) { $0 << 8 | UInt64($1) } }

func abiStampCommand(_ args: [String]) -> Bool {
  guard args.count >= 2 else { fail("usage: vx abi-stamp GOLDEN PROGRAM...") }
  let expected = interfaceStamp(golden: readBytes(args[0]))
  var wrong = 0
  for path in args.dropFirst() {
    do {
      let stamp = try interfaceStamp(readBytes(path))
      if stamp == expected { continue }
      complain("abi-stamp: \(path): \(stamp == nil ? "no stamp" : "another stamp")")
    } catch { complain("abi-stamp: \(path): \(error)") }
    wrong += 1
  }
  print("abi-stamp: \(args.count - 1) programs, \(wrong) without the stamp \(String(expected, radix: 16))")
  return wrong == 0
}

func mkbootfsCommand(_ args: [String]) -> Bool {
  guard args.count >= 2 else { fail("usage: vx mkbootfs OUT.img NAME=FILE...") }
  var files: [(name: String, contents: [UInt8])] = []
  for spec in args.dropFirst() {
    guard let eq = spec.firstIndex(of: "=") else { fail("mkbootfs: bad entry \(spec) (want name=file)") }
    files.append((String(spec[..<eq]), readBytes(String(spec[spec.index(after: eq)...]))))
  }
  do {
    writeBytes(try Bootfs.image(files), to: args[0])
  } catch {
    fail("mkbootfs: \(error)")
  }
  return true
}

/// "64M": 64 MiB (K, M or G, binary), or bytes.
func byteSize(_ text: String) -> UInt64? {
  guard let last = text.last else { return nil }
  let unit: UInt64? = switch last {
  case "K": 1 << 10
  case "M": 1 << 20
  case "G": 1 << 30
  default: nil
  }
  if let unit {
    guard let n = UInt64(text.dropLast()) else { return nil }
    let (bytes, overflow) = n.multipliedReportingOverflow(by: unit)
    return overflow ? nil : bytes
  }
  return UInt64(text)
}

/// vx disk FILE SIZE [NAME:SIZE[:TYPE[:GUID]]|NAME:*[:TYPE[:GUID]] ...] (vx-disk(1)): a
/// disk image of SIZE bytes, made anew, with a GUID partition table of
/// those partitions, each a Taisce partition on a 1 MiB boundary, or of
/// TYPE: `efi` an EFI system partition, made a FAT32 volume, or a GUID, a
/// partition of another system's, left as it is; `*` the rest. With
/// --encrypt, each volume is encrypted (D153 §3), with a key of its own
/// and one slot, opened by the passphrase on standard input. With
/// --device, FILE is a disk (a card in a reader), whose table is
/// rewritten and each partition's first and last MiB zeroed; with
/// --blank, the Taisce partitions are left for fs(4) to format.
func diskCommand(_ arguments: [String]) -> Bool {
  let usage = "usage: vx disk FILE SIZE [NAME:SIZE[:TYPE]|NAME:*[:TYPE] ...] [--man ROOT] [--encrypt] [--device] [--blank]"
  var args = arguments
  let device = args.contains("--device"), blank = args.contains("--blank")
  args.removeAll { $0 == "--device" || $0 == "--blank" }
  var manual: String?
  if let i = args.firstIndex(of: "--man") {
    guard i + 1 < args.count else { fail(usage) }
    manual = args[i + 1]
    args.removeSubrange(i...(i + 1))
  }
  var passphrase: [UInt8]?
  if let i = args.firstIndex(of: "--encrypt") {
    args.remove(at: i)
    guard let p = ToolSupport.passphrase() else { fail("disk: no passphrase on standard input") }
    passphrase = p
  }
  guard args.count >= 2, let size = byteSize(args[1]), size % UInt64(GPT.sectorSize) == 0 else { fail(usage) }
  var parts: [GPT.Partition] = []
  // Each partition's own GUID, where its word gives one.
  var unique: [[UInt8]?] = []
  for spec in args.dropFirst(2) {
    let fields = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard (2...4).contains(fields.count), fields.count == 2 || GPT.type(named: fields[2]) != nil,
      fields.count < 4 || GPT.guid(fields[3]) != nil
    else {
      fail("disk: bad partition \(spec) (want name:size or name:size:efi, or :taisce or a type's GUID, then :GUID for its own)")
    }
    let name = fields[0], amount = fields[1]
    unique.append(fields.count == 4 ? GPT.guid(fields[3]) : nil)
    let type = fields.count >= 3 ? GPT.type(named: fields[2])! : GPT.taisceType
    if amount == "*" {
      parts.append(GPT.Partition(name: name, sectors: nil, type: type))
    } else {
      guard let bytes = byteSize(amount), bytes % UInt64(GPT.sectorSize) == 0, bytes > 0 else {
        fail("disk: bad size in \(spec) (a multiple of \(GPT.sectorSize) bytes)")
      }
      parts.append(GPT.Partition(name: name, sectors: bytes / UInt64(GPT.sectorSize), type: type))
    }
  }
  let writes: [(offset: UInt64, bytes: [UInt8])]
  do throws(GPT.Failure) {
    // The disk's GUID is asked for first, then each partition's.
    var asked = -1
    writes = try GPT.table(parts, sectors: size / UInt64(GPT.sectorSize)) {
      defer { asked += 1 }
      if asked >= 0, asked < unique.count, let own = unique[asked] { return own }
      return GPT.random(from: (0..<16).map { _ in UInt8.random(in: 0...255) })
    }
  } catch {
    fail("disk: \(error.description)")
  }
  // A disk is written only when asked for, and only within it; a file
  // never with --device.
  var info = stat()
  let kind = stat(args[0], &info) == 0 ? info.st_mode & mode_t(S_IFMT) : 0
  let isDisk = kind == mode_t(S_IFCHR) || kind == mode_t(S_IFBLK)
  guard isDisk == device else {
    fail(device ? "disk: \(args[0]) isn't a disk" : "disk: \(args[0]) is a disk: write it with --device")
  }
  let fd = device ? open(args[0], O_RDWR) : open(args[0], O_WRONLY | O_CREAT | O_TRUNC, 0o644)
  guard fd >= 0 else { fail("disk: can't open \(args[0])") }
  defer { close(fd) }
  if device {
    var last = [UInt8](repeating: 0, count: GPT.sectorSize)
    let n = last.withUnsafeMutableBytes { pread(fd, $0.baseAddress, GPT.sectorSize, off_t(size) - off_t(GPT.sectorSize)) }
    guard n == GPT.sectorSize else { fail("disk: \(args[0]) is smaller than \(size) bytes") }
  } else {
    guard ftruncate(fd, off_t(size)) == 0 else { fail("disk: can't make \(args[0])") }
  }
  for w in writes {
    let n = w.bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, w.bytes.count, off_t(w.offset)) }
    guard n == w.bytes.count else { fail("disk: can't write \(args[0])") }
  }
  if device {
    // What the disk held before isn't taken for a file system: each
    // partition's first and last MiB zeroed.
    let zeros = [UInt8](repeating: 0, count: 1 << 20)
    for l in (try? GPT.layout(parts, sectors: size / UInt64(GPT.sectorSize))) ?? [] {
      let first = l.first * UInt64(GPT.sectorSize), end = (l.last + 1) * UInt64(GPT.sectorSize)
      for at in Set([first, max(first, end - UInt64(zeros.count))]) {
        let count = Int(min(UInt64(zeros.count), end - at))
        let n = zeros.withUnsafeBytes { pwrite(fd, $0.baseAddress, count, off_t(at)) }
        guard n == count else { fail("disk: can't write \(args[0])") }
      }
    }
    fsync(fd)
  }
  if blank { return true }
  // What was just written: a disk's size can't be asked on macOS, so its
  // table isn't read back, but laid out again.
  var made = [(name: String, type: [UInt8], first: UInt64, last: UInt64)]()
  if device {
    let laid = (try? GPT.layout(parts, sectors: size / UInt64(GPT.sectorSize))) ?? []
    made = zip(laid, parts).map { (name: $0.name, type: $1.type, first: $0.first, last: $0.last) }
  } else {
    made = partitions(args[0])
  }
  let disk = device ? size / UInt64(Layout.blockSize) : nil
  // Each EFI system partition a FAT32 volume (D132), labelled ESP.
  for p in made where p.type == GPT.efiType {
    fatFormat(args[0], offset: p.first * UInt64(GPT.sectorSize), length: (p.last + 1 - p.first) * UInt64(GPT.sectorSize),
              label: "ESP", hidden: UInt32(truncatingIfNeeded: p.first))
  }
  // Each partition a Taisce volume, labelled with its name (D105); the
  // first holds the manual, if asked.
  var first = true
  for p in made where p.type == GPT.taisceType {
    do throws(TaisceError) {
      let sealing = passphrase.map { ToolSupport.newKey(passphrase: $0) }
      var fs = try FileSystem.format(SealedDevice(try window(args[0], p, disk: disk), sealing: sealing.map { Sealing($0.key) }),
                                     label: Array(p.name.utf8), uuid: ToolSupport.uuid(), now: ToolSupport.now,
                                     keybag: sealing?.keybag)
      if first, let manual { try putManual(root: manual, in: &fs) }
      try fs.sync()
    } catch {
      fail("disk: can't make a volume on \(p.name): \(error)")
    }
    first = false
  }
  return true
}

/// The manual's pages at lib/man/SECTION/NAME, and its index at
/// lib/man/index, as bootfs holds them (D86).
func putManual<D: BlockDevice>(root: String, in fs: inout FileSystem<D>) throws(TaisceError) {
  let manual = Manual(root: root)
  let now = ToolSupport.now
  /// The directory `names` below the root, made as needed.
  func directory(_ names: [String]) throws(TaisceError) -> UInt64 {
    var at = FileSystem<D>.root
    for name in names {
      do throws(TaisceError) { at = try fs.lookup(at, Array(name.utf8)) } catch .notFound {
        at = try fs.create(at, Array(name.utf8), .directory, mode: 0o755, now: now)
      }
    }
    return at
  }
  func file(_ names: [String], _ bytes: [UInt8]) throws(TaisceError) {
    let dir = try directory(Array(names.dropLast()))
    let ino = try fs.create(dir, Array(names.last!.utf8), .file, mode: 0o644, now: now)
    if !bytes.isEmpty { try fs.write(ino, offset: 0, bytes, now: now) }
  }
  for page in manual.pages {
    // man/1/ls: lib/man/1/ls.
    let names = page.path.split(separator: "/").dropFirst().map(String.init)
    guard let data = FileManager.default.contents(atPath: "\(root)/\(page.path)") else { throw .io(EIO) }
    try file(["lib", "man"] + names, Array(data))
  }
  try file(["lib", "man", "index"], Array(manual.indexTSV.utf8))
}

/// The image's partitions, from its table.
func partitions(_ path: String) -> [(name: String, type: [UInt8], first: UInt64, last: UInt64)] {
  let fd = open(path, O_RDONLY)
  guard fd >= 0 else { fail("\(path): can't open") }
  defer { close(fd) }
  let size = lseek(fd, 0, SEEK_END)
  let table = GPT.Table.read(sectorSize: GPT.sectorSize, sectors: UInt64(max(size, 0)) / UInt64(GPT.sectorSize)) { sector, count in
    var b = [UInt8](repeating: 0, count: count * GPT.sectorSize)
    let n = b.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(sector) * off_t(GPT.sectorSize)) }
    return n == b.count ? b : nil
  }
  guard let table else { fail("\(path): no GUID partition table") }
  return table.used.map { (name: $0.name, type: $0.type, first: $0.first, last: $0.last) }
}

/// A partition of the image as a device, in Taisce's blocks.
func window(_ path: String, _ p: (name: String, type: [UInt8], first: UInt64, last: UInt64), disk: UInt64? = nil)
  throws(TaisceError) -> WindowDevice<FileDevice>
{
  let perBlock = UInt64(Layout.blockSize / GPT.sectorSize)
  guard p.first % perBlock == 0 else { throw .outOfRange }
  let base = if let disk { try FileDevice(path: path, disk: disk) } else { try FileDevice(path: path) }
  return try WindowDevice(base, first: p.first / perBlock, count: (p.last + 1 - p.first) / perBlock)
}

/// vx fsck FILE [PARTITION] (vx-disk(1)): mounts the image's Taisce volume
/// (the partition named, or its first) and checks every node and invariant.
func fsckCommand(_ args: [String]) -> Bool {
  guard args.count == 1 || args.count == 2 else { fail("usage: vx fsck FILE [PARTITION]") }
  let parts = partitions(args[0]).filter { args.count == 1 ? $0.type == GPT.taisceType : $0.name == args[1] }
  guard let p = parts.first else { fail("fsck: \(args[0]): no such partition") }
  do throws(TaisceError) {
    // An encrypted volume is opened by the passphrase on standard input.
    var device = SealedDevice(try window(args[0], p))
    if let keybag = try Volume.newestSuperblock(&device).keybag {
      guard let passphrase = ToolSupport.passphrase() else { fail("fsck: no passphrase on standard input") }
      guard let key = keybag.unlock(passphrase) else { fail("fsck: \(args[0]) \(p.name): no slot takes the passphrase") }
      device.sealing = Sealing(key)
    }
    var fs = try FileSystem.mount(device)
    let nodes = try fs.check()
    let a = fs.engine.store.volume.allocator
    say("fsck: \(args[0]) \(p.name): clean at txg \(fs.engine.store.volume.superblock.txg); \(nodes) files and "
      + "directories; \(a.blockCount - a.freeCount) of \(a.blockCount) blocks in use")
    return true
  } catch {
    complain("fsck: \(args[0]) \(p.name): \(error)")
    return false
  }
}
