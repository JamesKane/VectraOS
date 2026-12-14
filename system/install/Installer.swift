// SPDX-License-Identifier: BSD-3-Clause

// The installer's work (install(8), D192): VectraOS into free space on a
// disk, beside the systems already there. Its plan is Plan.swift's; what is
// here reads the disks through sd(3), carries the plan out (a table
// edit through disk(1)'s DiskTool, a FAT32 volume through fs/fat32, the
// files from bootfs's `lib/install`), checks every file it wrote, and
// leaves the request that makes the boot entry on the stick's ESP.
//
// Order, so that a failure leaves nothing half done that matters: the
// disk and an existing ESP are checked first (it must be FAT32 with room,
// before any table is written); then the table; then the files; then,
// last, the request, which is what makes the installed system start.

import IPC
import Node
import Sd
import Sys
#if canImport(Fat32)
import Fat32
#endif

/// A disk the installer has looked at.
struct FoundDisk {
  let path: String
  let sectors: UInt64
  let sectorSize: Int
  /// Nil for a disk with no table, or one that fails its checks.
  let table: GPT.Table?
}

/// What the installer puts on the ESP: a file of bootfs's, and where it goes.
struct PayloadFile {
  let source: String
  let directory: [String]
  let name: String
  let size: UInt64
  var destination: String { (directory + [name]).joined(separator: "/") }
}

enum Installer {
  static let payloadDirectory = "/lib/install"

  static func say(_ text: String) { print("install: " + text) }

  /// Whether `text` starts with `prefix`, by bytes.
  static func starts(_ text: String, with prefix: String) -> Bool {
    let t = Array(text.utf8), p = Array(prefix.utf8)
    return t.count >= p.count && t[0..<p.count].elementsEqual(p)
  }

  /// Whether `text` holds `part`.
  static func has(_ text: String, _ part: String) -> Bool {
    let t = Array(text.utf8), p = Array(part.utf8)
    guard p.count <= t.count else { return false }
    for i in 0...(t.count - p.count) where t[i..<(i + p.count)].elementsEqual(p) { return true }
    return false
  }

  /// A FAT32 error in words (Embedded Swift can't print an enum).
  static func words(_ e: FatError) -> String {
    switch e {
    case .io: "i/o error"
    case .notFat32: "not a FAT32 volume"
    case .corrupt: "the volume's structures contradict themselves"
    case .notFound: "file does not exist"
    case .exists: "file already exists"
    case .notDirectory: "not a directory"
    case .isDirectory: "is a directory"
    case .notEmpty: "directory not empty"
    case .badName: "bad name"
    case .noSpace: "no room"
    case .tooBig: "file too big"
    case .readOnly: "read-only"
    case .tooSmall: "too small for FAT32 (65525 clusters)"
    }
  }

  /// A FAT32 operation, its failure said as the installer's.
  static func fat<T>(_ what: String, _ body: () throws(FatError) -> T) throws(InstallFailure) -> T {
    do throws(FatError) { return try body() } catch { throw InstallFailure("\(what): \(words(error))") }
  }

  // MARK: Asking

  /// A line typed on the console, or nil if there is none to ask.
  static func ask(_ prompt: String, _ ns: Namespace, _ console: inout NodeIPC.NodeClient?) -> String? {
    if console == nil { console = try? ns.open("/dev/cons") }
    guard console != nil else { return nil }
    print(prompt)
    guard let bytes = try? console!.read(offset: 0, max: 256), !bytes.isEmpty else { return nil }
    var line = bytes
    while let last = line.last, last == 0x0A || last == 0x0D || last == 0x20 { line.removeLast() }
    return String(decoding: line, as: UTF8.self)
  }

  // MARK: Looking

  static func lines(_ text: String) -> [[String]] {
    text.utf8.split(separator: 0x0A).map { l in
      l.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
    }
  }

  /// The payload the stick's bootfs carries, from `lib/install/files`:
  /// lines of a source file and its destination in the ESP; the
  /// source `loader.efi` is the loader the boot entry is for.
  static func payload(_ ns: Namespace) throws(InstallFailure) -> (files: [PayloadFile], loader: String) {
    guard let list = ns.readText(payloadDirectory + "/files") else {
      throw InstallFailure("no \(payloadDirectory)/files: this image carries nothing to install")
    }
    var files: [PayloadFile] = []
    var loader = ""
    for words in lines(list) {
      guard words.count == 2 else { continue }
      let parts = words[1].utf8.split(separator: 0x2F).map { String(decoding: $0, as: UTF8.self) }
      guard let name = parts.last else { continue }
      let path = payloadDirectory + "/" + words[0]
      guard var f = try? ns.open(path), let st = try? f.stat(fields: NodeIPC.Fields.size) else {
        throw InstallFailure("can't open \(path)")
      }
      files.append(PayloadFile(source: path, directory: Array(parts.dropLast()), name: name, size: st.size))
      if NodeIPC.same(words[0], "loader.efi") { loader = "\\" + parts.joined(separator: "\\") }
    }
    guard !files.isEmpty, !loader.isEmpty else {
      throw InstallFailure("\(payloadDirectory)/files names no loader.efi to install")
    }
    return (files, loader)
  }

  /// Every sd(3) disk in /dev: its geometry and, if it has one, its table.
  static func disks(_ ns: Namespace) -> [FoundDisk] {
    var found: [FoundDisk] = []
    guard let all = try? ns.list("/dev", fields: NodeIPC.Fields.size) else { return found }
    for s in all where starts(s.name, with: "sd") && s.qid.kind == .directory {
      let path = "/dev/" + s.name
      guard var d = try? DiskTool.open(path, in: ns), d.sectors > 0 else { continue }
      let table = try? DiskTool.table(&d, path)
      found.append(FoundDisk(path: path, sectors: d.sectors, sectorSize: d.sectorSize, table: table))
    }
    return found
  }

  /// The file sd(3) serves a partition at, as the unit's `ctl` lists it by
  /// sector; never a guess from the table's name, which may be another
  /// partition's file.
  static func partitionPath(_ disk: String, _ e: GPT.Entry, _ ns: Namespace) throws(InstallFailure) -> String {
    guard let name = servedPartitionName(ctl: ns.readText(disk + "/ctl") ?? "", first: e.first) else {
      throw InstallFailure("\(disk) serves no partition at sector \(e.first)")
    }
    return disk + "/" + name
  }

  // MARK: FAT32

  static func fatNow() -> FatTime { FatTime(unixNanoseconds: Clock.realtime()) }

  static func device(_ partition: String, _ disk: String, sectorSize: Int, _ ns: Namespace) throws(InstallFailure) -> NodeFatDevice {
    guard let channel = try? ns.open(partition).takeChannel() else { throw InstallFailure("can't open \(partition)") }
    let ctl = try? ns.open(disk + "/ctl").takeChannel()
    do throws(FatError) {
      return try NodeFatDevice(channel, ctl: ctl, sectorSize: sectorSize)
    } catch {
      throw InstallFailure("\(partition): \(words(error))")
    }
  }

  static func mount(_ partition: String, _ disk: String, sectorSize: Int, _ ns: Namespace) throws(InstallFailure) -> Volume<NodeFatDevice> {
    let d = try device(partition, disk, sectorSize: sectorSize, ns)
    do throws(FatError) { return try Volume(d) } catch {
      throw InstallFailure("\(partition) holds no FAT32 volume (\(words(error))); the installer formats a partition it makes, never one that is there")
    }
  }

  /// A new FAT32 volume on `partition`, mounted.
  static func format(
    _ partition: String, _ disk: String, sectorSize: Int, first: UInt64, _ ns: Namespace
  ) throws(InstallFailure) -> Volume<NodeFatDevice> {
    var d = try device(partition, disk, sectorSize: sectorSize, ns)
    let id: [UInt8]
    do throws(Status) { id = try CPRNG.draw(count: 4) } catch { throw InstallFailure("no random numbers for a volume's serial number") }
    let serial = UInt32(id[0]) | UInt32(id[1]) << 8 | UInt32(id[2]) << 16 | UInt32(id[3]) << 24
    try fat("can't format \(partition)") { () throws(FatError) in
      try Volume<NodeFatDevice>.format(
        &d, label: Array("VECTRAOS".utf8), volumeID: serial, now: fatNow(), hiddenSectors: UInt32(truncatingIfNeeded: first))
    }
    return try mount(partition, disk, sectorSize: sectorSize, ns)
  }

  /// The directory `path` of the volume, each part made if it isn't there.
  static func directory(_ v: inout Volume<NodeFatDevice>, _ path: [String]) throws(InstallFailure) -> Entry {
    var dir = v.root
    for part in path {
      let here = dir
      dir = try fat("ESP: \(part)") { () throws(FatError) in
        if let e = try v.lookup(here, Array(part.utf8)) {
          guard e.isDirectory else { throw FatError.notDirectory }
          return e
        }
        return try v.create(here, Array(part.utf8), directory: true, now: fatNow())
      }
    }
    return dir
  }

  /// A chunk of `file`, up to `count` bytes from `offset`, of however many reads it takes.
  static func chunk(_ file: inout NodeIPC.NodeClient, _ offset: UInt64, _ count: Int) throws(InstallFailure) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(count)
    while out.count < count {
      let part: [UInt8]
      do throws(NodeIPC.NodeClient.Failure) {
        part = try file.read(offset: offset + UInt64(out.count), max: UInt32(min(count - out.count, NodeIPC.maxIO)))
      } catch {
        throw InstallFailure("reading a file of the image failed")
      }
      if part.isEmpty { break }
      out += part
    }
    return out
  }

  static let copyChunk = 1 << 20

  /// Writes `f`'s bytes to `dir`/`name` in the volume (a file there is
  /// replaced), and reads them back against the source.
  static func put(_ v: inout Volume<NodeFatDevice>, _ f: PayloadFile, in dir: Entry, _ ns: Namespace) throws(InstallFailure) {
    guard var source = try? ns.open(f.source) else { throw InstallFailure("can't open \(f.source)") }
    var entry = try fat("writing \(f.destination)") { () throws(FatError) in
      if var old = try v.lookup(dir, Array(f.name.utf8)) {
        guard !old.isDirectory else { throw FatError.isDirectory }
        if old.size > 0 { try v.resize(&old, to: 0, now: fatNow()) }
        return old
      }
      return try v.create(dir, Array(f.name.utf8), directory: false, now: fatNow())
    }
    var at: UInt64 = 0
    while at < f.size {
      let bytes = try chunk(&source, at, copyChunk)
      guard !bytes.isEmpty else { throw InstallFailure("\(f.source) ends before its \(f.size) bytes") }
      try fat("writing \(f.destination)") { () throws(FatError) in try v.write(&entry, offset: at, bytes, now: fatNow()) }
      at += UInt64(bytes.count)
    }
    try fat("writing \(f.destination)") { () throws(FatError) in try v.sync() }
    // What the volume holds now is what the image carries.
    var back = try fat("reading back \(f.destination)") { () throws(FatError) in try v.lookup(dir, Array(f.name.utf8)) } ?? entry
    guard UInt64(back.size) == f.size else {
      throw InstallFailure("\(f.destination) is \(back.size) bytes after it was written, not \(f.size)")
    }
    at = 0
    while at < f.size {
      let want = try chunk(&source, at, copyChunk)
      let got = try fat("reading back \(f.destination)") { () throws(FatError) in try v.read(&back, offset: at, count: want.count) }
      guard got == want else { throw InstallFailure("\(f.destination) reads back other than it was written, near byte \(at)") }
      at += UInt64(want.count)
    }
    say("\(f.destination): \(f.size) bytes, read back whole")
  }

  /// The volume's free bytes, and what the files it would replace hold.
  static func room(_ v: inout Volume<NodeFatDevice>, _ files: [PayloadFile]) throws(InstallFailure) -> (free: UInt64, replaced: UInt64) {
    var replaced: UInt64 = 0
    for f in files {
      var dir = v.root
      var there = true
      for part in f.directory {
        let here = dir
        let e = try fat("reading the ESP") { () throws(FatError) in try v.lookup(here, Array(part.utf8)) }
        if let e, e.isDirectory { dir = e } else { there = false; break }
      }
      guard there else { continue }
      let here = dir
      let old = try fat("reading the ESP") { () throws(FatError) in try v.lookup(here, Array(f.name.utf8)) }
      if let old, !old.isDirectory { replaced += UInt64(old.size) }
    }
    return (try fat("reading the ESP") { () throws(FatError) in try v.freeBytes() }, replaced)
  }

  // MARK: The stick

  /// The stick's ESP: `--stick`'s disk, or the removable disk (`sdU`) whose
  /// EFI system partition holds a `\croi\bootfs.img`.
  static func findStick(_ options: Options, _ all: [FoundDisk], _ ns: Namespace) -> (disk: FoundDisk, esp: GPT.Entry)? {
    for d in all {
      if let want = options.stick {
        guard NodeIPC.same(d.path, want) else { continue }
      } else if !starts(d.path, with: "/dev/sdU") {
        continue
      }
      guard let t = d.table else { continue }
      for e in t.used where e.type == GPT.efiType {
        guard let path = try? partitionPath(d.path, e, ns),
              var v = try? mount(path, d.path, sectorSize: d.sectorSize, ns)
        else { continue }
        let root = v.root
        guard let croi = (try? v.lookup(root, Array("croi".utf8))) ?? nil, croi.isDirectory,
              (try? v.lookup(croi, Array("bootfs.img".utf8))) ?? nil != nil
        else { continue }
        return (d, e)
      }
    }
    return nil
  }

  /// The stick's `\croi\install`, if it has one: the words that answer what the installer asks.
  static func answers(on stick: (disk: FoundDisk, esp: GPT.Entry), _ ns: Namespace) -> [UInt8]? {
    guard let path = try? partitionPath(stick.disk.path, stick.esp, ns),
          var v = try? mount(path, stick.disk.path, sectorSize: stick.disk.sectorSize, ns)
    else { return nil }
    let root = v.root
    guard let croi = (try? v.lookup(root, Array("croi".utf8))) ?? nil,
          var file = (try? v.lookup(croi, Array("install".utf8))) ?? nil, !file.isDirectory, file.size > 0, file.size <= 4096
    else { return nil }
    return try? v.read(&file, offset: 0, count: Int(file.size))
  }

  // MARK: Running

  /// What the installer does: reads the disks, decides, carries it out.
  /// Returns normally when the system is installed and the request written.
  static func run(_ args: [String], in ns: Namespace) throws(InstallFailure) {
    var options = try Options.parse(args)
    let (files, loader) = try payload(ns)
    let total = files.reduce(0) { $0 + $1.size }
    say("the image carries \(files.count) files, \(GPT.sizeText(total)), for \(loader)")

    // devmgr binds the devices a moment into the boot, and a stick or a drive
    // comes up after its driver: wait for them, up to 30 s. The stick's
    // `\croi\install` may say what the command line doesn't.
    var all = disks(ns)
    var stick = findStick(options, all, ns)
    let noStick = options.stick.map { NodeIPC.same($0, "none") } ?? false
    let settled = Clock.monotonic() + 30_000_000_000
    func bound() -> Bool {
      // `bound N unanswered 0`: every driver has answered.
      let last = lines(ns.readText("/mnt/devmgr/status") ?? "").last ?? []
      return last.count == 4 && NodeIPC.same(last[0], "bound") && NodeIPC.same(last[3], "0")
    }
    while Clock.monotonic() < settled, !(bound() && (stick != nil || noStick)) {
      sleep(until: Clock.monotonic() + 500_000_000)
      all = disks(ns)
      stick = findStick(options, all, ns)
    }
    if let stick, let text = answers(on: stick, ns) {
      let words = Options.words(text)
      say("answers on the stick, \\croi\\install: \(words.joined(separator: " "))")
      options = options.filling(from: try Options.parse(words))
    }
    while Clock.monotonic() < settled, let want = options.disk, !all.contains(where: { NodeIPC.same($0.path, want) }) {
      sleep(until: Clock.monotonic() + 500_000_000)
      all = disks(ns)
    }
    for d in all {
      var tag = ""
      if let stick, NodeIPC.same(stick.disk.path, d.path) { tag = " (the stick this booted from)" }
      if let t = d.table {
        DiskTool.list(t, d.path) { line in say(starts(line, with: "disk") ? line + tag : line) }
      } else {
        say("disk \(d.path) \(d.sectors) sectors of \(d.sectorSize) bytes: no GUID partition table" + tag)
      }
    }
    let candidates = all.filter { d in
      guard let t = d.table, !t.free().isEmpty else { return false }
      if let stick { return !NodeIPC.same(stick.disk.path, d.path) }
      return true
    }
    var console: NodeIPC.NodeClient? = nil

    // Which disk.
    if options.disk == nil {
      let names = candidates.map { $0.path }.joined(separator: " ")
      guard !options.yes else { throw InstallFailure("--yes needs --disk SD: the disks with free space are \(names)") }
      guard !candidates.isEmpty else { throw InstallFailure("no disk has free space: nothing is installed") }
      guard let a = ask("install: which disk? (\(names))", ns, &console), !a.isEmpty else {
        throw InstallFailure("no disk chosen: --disk SD says it without asking")
      }
      options.disk = a
    }
    let wanted = options.disk!
    guard let target = all.first(where: { NodeIPC.same($0.path, wanted) }) else {
      throw InstallFailure("no disk \(wanted)")
    }
    if let stick, NodeIPC.same(stick.disk.path, target.path) { throw InstallFailure("\(target.path) is the stick this booted from") }
    guard var table = target.table else {
      throw InstallFailure("\(target.path) has no GUID partition table, or its checksums are wrong: it won't be given one")
    }

    // Which ESP, where the entry goes.
    if options.esp == nil, !options.yes, table.used.contains(where: { $0.type == GPT.efiType }) {
      if let a = ask("install: ESP? (`new`, a partition's name or #N; enter for the disk's only one)", ns, &console), !a.isEmpty {
        options.esp = NodeIPC.same(a, "new") ? .made : .existing(a)
      }
    }
    if options.place == nil, !options.yes {
      if let a = ask("install: boot entry `first` or `last` in the firmware's order? (enter for first)", ns, &console),
         NodeIPC.same(a, "first") || NodeIPC.same(a, "last") {
        options.place = a
      }
    }
    let place = options.place ?? "first"
    let plan = try Plan.make(table: table, disk: target.path, options: options, payload: total)
    for l in plan.lines(sectorSize: target.sectorSize) { say("plan: " + l) }
    say("plan: the boot entry goes \(place) in the firmware's order, after the files are written; nothing of another system is changed")
    if !options.yes {
      guard let a = ask("install: type `yes` to install on \(target.path)", ns, &console), NodeIPC.same(a, "yes") else {
        throw InstallFailure("not confirmed: nothing was changed")
      }
    }

    // An existing ESP is checked before anything is written, and let go:
    // sd(3) reads the new table only while no partition is open.
    if case .existing(let e) = plan.esp {
      var v = try mount(try partitionPath(target.path, e, ns), target.path, sectorSize: target.sectorSize, ns)
      let (free, replaced) = try room(&v, files)
      guard free + replaced >= total else {
        throw InstallFailure("the ESP '\(e.name)' has \(GPT.sizeText(free + replaced)) for the files (\(GPT.sizeText(total))): not enough")
      }
      say("ESP '\(e.name)': FAT32, \(GPT.sizeText(free)) free: its other files stay as they are")
    }

    // The table: the partitions, in free space.
    let random: [UInt8]
    do throws(Status) { random = try CPRNG.draw(count: 64) } catch { throw InstallFailure("no random numbers for GUIDs") }
    var drawn = 0
    let (espEntry, taisce) = try plan.apply(&table) {
      let at = 16 * (drawn % 4)
      drawn += 1
      return GPT.random(from: Array(random[at..<(at + 16)]))
    }
    do throws(DiskFailure) {
      if plan.changesTable {
        var dev = try DiskTool.open(target.path, in: ns)
        try DiskTool.commit(&dev, table, target.path)
      }
    } catch {
      // The table is written; sd(3) learns of a closed partition when it next serves it, so
      // a `reread` right after one is refused once more: it is asked again.
      var reread = false
      if has(error.text, "while a partition is open") {
        for _ in 0..<40 where !reread {
          sleep(until: Clock.monotonic() + 50_000_000)
          reread = ns.writeText(target.path + "/ctl", "reread")
        }
      }
      guard reread else { throw InstallFailure(error.text) }
    }
    let sectorBytes = UInt64(target.sectorSize)
    let taiscePath = try partitionPath(target.path, taisce, ns)
    if case .made = plan.esp {
      let espPath = try partitionPath(target.path, espEntry, ns)
      say("made \(espPath): EFI system partition, \(GPT.sizeText(espEntry.sectors * sectorBytes))")
    }
    if plan.keepTaisce == nil {
      say("made \(taiscePath): taisce, \(GPT.sizeText(taisce.sectors * sectorBytes))")
      // Its first and last MiB zeroed, so that no old volume's superblocks are mounted; fs formats it at its first boot.
      try wipe(taiscePath, sectors: taisce.sectors, sectorSize: target.sectorSize, ns)
    } else {
      say("kept \(taiscePath): taisce, \(GPT.sizeText(taisce.sectors * sectorBytes)), as it is")
    }

    // The ESP: made and formatted, or the one that is there; then the files.
    var volume: Volume<NodeFatDevice>
    if case .made = plan.esp {
      volume = try format(try partitionPath(target.path, espEntry, ns), target.path, sectorSize: target.sectorSize,
                          first: espEntry.first, ns)
      say("formatted the ESP as FAT32")
    } else {
      volume = try mount(try partitionPath(target.path, espEntry, ns), target.path, sectorSize: target.sectorSize, ns)
    }
    for f in files {
      let dir = try directory(&volume, f.directory)
      try put(&volume, f, in: dir, ns)
    }
    try fat("ESP") { () throws(FatError) in try volume.sync() }

    // The request: the loader on the stick makes the entry when the stick boots again.
    let espGUID = GPT.text(guid: espEntry.unique)
    let request = "place=\(place)\ntarget=\(espGUID):\(loader)\nnext\n"
    guard let stick else {
      say("no stick to write the request to; a \\croi\\bootentry on the ESP of a loader that boots first would hold:")
      say(request)
      if noStick { return }
      throw InstallFailure("installed, but the boot entry's request has nowhere to go (--stick SD names the stick, `--stick none` says there is none)")
    }
    var sv = try mount(try partitionPath(stick.disk.path, stick.esp, ns), stick.disk.path, sectorSize: stick.disk.sectorSize, ns)
    let croi = try directory(&sv, ["croi"])
    try putText(&sv, request, in: croi, name: "bootentry")
    say("request on the stick, \\croi\\bootentry: place=\(place), the entry for \(loader) on \(espGUID), next")
    say("done: boot the stick again, and its loader makes the entry and starts the installed system")
  }

  /// Zeros the first and last MiB of `partition`.
  static func wipe(_ partition: String, sectors: UInt64, sectorSize: Int, _ ns: Namespace) throws(InstallFailure) {
    guard var p = try? ns.open(partition) else { throw InstallFailure("can't open \(partition)") }
    let mib = 1 << 20
    let zeros = [UInt8](repeating: 0, count: NodeIPC.maxIO)
    let size = sectors * UInt64(sectorSize)
    for offset in [0, size - UInt64(mib)] {
      var done = 0
      while done < mib {
        let n = min(NodeIPC.maxIO, mib - done)
        do throws(NodeIPC.NodeClient.Failure) {
          guard try p.write(offset: offset + UInt64(done), n == zeros.count ? zeros : Array(zeros[0..<n])) == UInt32(n) else {
            throw .remote(.io)
          }
        } catch {
          throw InstallFailure("zeroing \(partition) failed")
        }
        done += n
      }
    }
  }

  /// A text file `name` in `dir`, replaced if there.
  static func putText(_ v: inout Volume<NodeFatDevice>, _ text: String, in dir: Entry, name: String) throws(InstallFailure) {
    let bytes = Array(text.utf8)
    var e = try fat("writing \(name)") { () throws(FatError) in
      if var old = try v.lookup(dir, Array(name.utf8)) {
        if old.size > 0 { try v.resize(&old, to: 0, now: fatNow()) }
        return old
      }
      return try v.create(dir, Array(name.utf8), directory: false, now: fatNow())
    }
    try fat("writing \(name)") { () throws(FatError) in
      try v.write(&e, offset: 0, bytes, now: fatNow())
      try v.sync()
    }
  }
}
