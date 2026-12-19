// [BM] // bin/update [--esp DIR] [--status FILE] [--in-place] LABEL=SOURCE ... (update(8), D202):
// the installed system's loader, kernel, bootfs or command line, replaced on
// its ESP, which the esp service serves (fatfs(4)) at DIR, `/mnt/esp`, to the
// cpu server's sessions only. A new copy is written as `NAME.new` beside the old
// where the ESP has the room (UpdatePlan decides), summed as it is read from the
// source and read back from the volume, and swapped in by renames; where there
// is no room it is written over the old, which is said. Nothing else on the ESP
// is read or written but the files named: other systems' files, and the
// loader's directory, stay as they are.
//
// Where the ESP has the room for a second copy of kernel, bootfs and cmdline
// (a slot, D204), they are written whole into the slot that isn't running, read
// back, and the slot record (BootSlot, `croi/slot`) is changed last to start it
// on trial: a cut before that leaves the running system as it was. `--commit`,
// `--rollback` and `--slots` change and show that record.

import BootSlot
import FDIO
import IPC
import Node
import Sys
import UpdatePlan

struct Failure: Error {
  let text: String
  init(_ text: String) { self.text = text }
}

/// What a line is said through: the cpu session's terminal (`/mnt/term/dev/cons`), if the program has one, else the system log.
nonisolated(unsafe) var sayThrough: Namespace? = nil

func say(_ text: String) {
  let bytes = Array(("update: " + text + "\n").utf8)
  if let ns = sayThrough, var c = try? ns.open("/mnt/term/dev/cons") {
    var at = 0
    while at < bytes.count {
      let n = min(bytes.count - at, NodeIPC.maxIO)
      guard (try? c.write(offset: 0, Array(bytes[at..<(at + n)]))) != nil else { Log.write(String(decoding: bytes, as: UTF8.self)); return }
      at += n
    }
    return
  }
  Log.write(String(decoding: bytes, as: UTF8.self))
}

let usage = "usage: update [--esp DIR] [--status FILE] [--in-place] [--no-slot] [--tries N] kernel|bootfs|cmdline|loader=SOURCE ... | update --commit [--if-trial] | --rollback | --slots"

/// A file the update replaces: where it is, where its new bytes come from.
struct Target {
  var file: UpdatePlan.File
  var directory: String
  var source: String
  var path: String { directory + "/" + file.name }
  var shown: String { file.path.joined(separator: "/") }
}

/// How an error of Node reads.
func why(_ e: NodeIPC.NodeClient.Failure) -> String { NamespaceError(e).text }

/// A file's reads and writes, through messages.
struct NodeFile: ~Copyable {
  static let preferredIO = 65536
  var client: NodeIPC.NodeClient
  init(_ client: consuming NodeIPC.NodeClient) { self.client = client }
  mutating func read(offset: UInt64, max: Int) throws(NodeIPC.NodeClient.Failure) -> [UInt8] {
    try client.read(offset: offset, max: UInt32(max))
  }
  mutating func write(offset: UInt64, _ bytes: [UInt8]) throws(NodeIPC.NodeClient.Failure) {
    var done = 0
    while done < bytes.count {
      let n = Int(try client.write(offset: offset + UInt64(done), Array(bytes[done..<min(bytes.count, done + NodeIPC.maxIO)])))
      guard n > 0 else { throw .remote(.io) }
      done += n
    }
  }
  mutating func finish() throws(NodeIPC.NodeClient.Failure) {}
}

/// A number from decimal text.
func number<S: Sequence>(_ text: S) -> UInt64? where S.Element == UInt8 {
  var n: UInt64 = 0
  var any = false
  for b in text {
    guard b >= 0x30, b <= 0x39 else { return nil }
    n = n &* 10 &+ UInt64(b - 0x30)
    any = true
  }
  return any ? n : nil
}

/// The volume's free bytes and its cluster size, from fatfs(4)'s `status`: its
/// `clusters N size S` and `free F of T bytes` lines.
func volumeRoom(_ text: String) -> (free: UInt64, cluster: UInt64)? {
  var free: UInt64?, cluster: UInt64?
  for line in text.utf8.split(separator: 0x0A) {
    let w = line.split(separator: 0x20)
    if w.count >= 4, w[0].elementsEqual("clusters".utf8), w[2].elementsEqual("size".utf8) { cluster = number(w[3]) }
    if w.count >= 3, w[0].elementsEqual("free".utf8) { free = number(w[1]) }
  }
  guard let free, let cluster else { return nil }
  return (free, cluster)
}

enum Update {
  static let chunk = NodeFile.preferredIO

  /// The entries of `directory`, or why not.
  static func entries(_ directory: String, _ ns: Namespace) throws(Failure) -> [NodeIPC.Stat] {
    do throws(NamespaceError) { return try ns.list(directory, fields: NodeIPC.Fields.size) } catch {
      throw Failure("\(directory): \(error.text)")
    }
  }

  static func find(_ name: String, in list: [NodeIPC.Stat]) -> NodeIPC.Stat? {
    list.first { NodeIPC.same($0.name, name) && $0.qid.kind == .file }
  }

  static func remove(_ path: String, _ ns: Namespace) throws(Failure) {
    var c: NodeIPC.NodeClient
    do throws(NamespaceError) { c = try ns.open(path) } catch { throw Failure("can't remove \(path): \(error.text)") }
    do throws(NodeIPC.NodeClient.Failure) { try c.remove() } catch { throw Failure("can't remove \(path): \(why(error))") }
  }

  static func rename(_ path: String, to name: String, _ ns: Namespace) throws(Failure) {
    do throws(NamespaceError) { try ns.wstat(path, NodeIPC.Wstat(name: name)) } catch {
      throw Failure("can't rename \(path) to \(name): \(error.text)")
    }
  }

  /// `source`'s bytes written to `target` (made if `create`), summed as they are read.
  static func copy(_ source: String, to target: String, create: Bool, size: UInt64, _ ns: Namespace) throws(Failure) -> UpdatePlan.Sum {
    var sum = UpdatePlan.Sum()
    var from: NodeFile, to: NodeFile
    do throws(NamespaceError) {
      from = NodeFile(try ns.open(source))
    } catch {
      throw Failure("\(source): \(error.text)")
    }
    do throws(NamespaceError) {
      if create { try ns.create(target, kind: .file) }
      to = NodeFile(try ns.open(target))
    } catch {
      throw Failure("\(target): \(error.text)")
    }
    var offset: UInt64 = 0
    while offset < size {
      let bytes: [UInt8]
      do throws(NodeIPC.NodeClient.Failure) { bytes = try from.read(offset: offset, max: Int(min(UInt64(chunk), size - offset))) } catch {
        throw Failure("reading \(source): \(why(error))")
      }
      guard !bytes.isEmpty else { throw Failure("\(source) ends at \(offset), before its \(size) bytes") }
      do throws(NodeIPC.NodeClient.Failure) { try to.write(offset: offset, bytes) } catch {
        throw Failure("writing \(target): \(why(error))")
      }
      sum.add(bytes)
      offset += UInt64(bytes.count)
    }
    do throws(NodeIPC.NodeClient.Failure) { try to.finish() } catch { throw Failure("writing \(target): \(why(error))") }
    return sum
  }

  /// `path` read back whole against `want`.
  static func verify(_ path: String, _ want: UpdatePlan.Sum, _ ns: Namespace) throws(Failure) {
    var sum = UpdatePlan.Sum()
    var f: NodeFile
    do throws(NamespaceError) { f = NodeFile(try ns.open(path)) } catch { throw Failure("reading back \(path): \(error.text)") }
    var offset: UInt64 = 0
    while offset < want.count {
      let bytes: [UInt8]
      do throws(NodeIPC.NodeClient.Failure) { bytes = try f.read(offset: offset, max: Int(min(UInt64(chunk), want.count - offset))) } catch {
        throw Failure("reading back \(path): \(why(error))")
      }
      guard !bytes.isEmpty else { break }
      sum.add(bytes)
      offset += UInt64(bytes.count)
    }
    guard sum == want else {
      throw Failure("\(path) reads back other than it was written (\(sum.count) of \(want.count) bytes read, sums differ)")
    }
  }

  /// The size of `path`, a source file.
  static func sizeOf(_ path: String, _ ns: Namespace) throws(Failure) -> UInt64 {
    var f: NodeIPC.NodeClient
    do throws(NamespaceError) { f = try ns.open(path) } catch { throw Failure("\(path): \(error.text)") }
    do throws(NodeIPC.NodeClient.Failure) { return try f.stat(fields: NodeIPC.Fields.size).size } catch { throw Failure("\(path): \(why(error))") }
  }

  /// What the command line asks.
  struct Options {
    enum Action { case update, commit, rollback, show }
    var esp = "/mnt/esp", statusFile = ""
    var soft = false
    var inPlace = false, noSlot = false
    var tries = 3
    var action = Action.update
    var wanted: [(label: String, source: String)] = []
  }

  static func parse(_ args: [String]) throws(Failure) -> Options {
    var o = Options()
    var actions = 0
    var i = 0
    while i < args.count {
      let a = args[i]
      if NodeIPC.same(a, "--esp") || NodeIPC.same(a, "--status") || NodeIPC.same(a, "--tries") {
        guard i + 1 < args.count else { throw Failure(usage) }
        if NodeIPC.same(a, "--esp") {
          o.esp = args[i + 1]
        } else if NodeIPC.same(a, "--status") {
          o.statusFile = args[i + 1]
        } else {
          guard let n = number(args[i + 1].utf8), n >= 1, n <= UInt64(BootSlot.maxTries) else {
            throw Failure("--tries takes 1 to \(BootSlot.maxTries)")
          }
          o.tries = Int(n)
        }
        i += 2
        continue
      }
      if NodeIPC.same(a, "--if-trial") {
        o.soft = true
      } else if NodeIPC.same(a, "--in-place") {
        o.inPlace = true
      } else if NodeIPC.same(a, "--no-slot") {
        o.noSlot = true
      } else if NodeIPC.same(a, "--commit") {
        o.action = .commit
        actions += 1
      } else if NodeIPC.same(a, "--rollback") {
        o.action = .rollback
        actions += 1
      } else if NodeIPC.same(a, "--slots") {
        o.action = .show
        actions += 1
      } else {
        let parts = a.utf8.split(separator: 0x3D, maxSplits: 1).map { String(decoding: $0, as: UTF8.self) }
        guard parts.count == 2, UpdatePlan.labels.contains(where: { NodeIPC.same($0, parts[0]) }) else {
          throw Failure("\(a): not kernel=, bootfs=, cmdline= or loader= and a source file")
        }
        guard !o.wanted.contains(where: { NodeIPC.same($0.label, parts[0]) }) else { throw Failure("\(parts[0]) twice") }
        o.wanted.append((parts[0], parts[1]))
      }
      i += 1
    }
    guard actions <= 1, o.action == .update || o.wanted.isEmpty else { throw Failure(usage) }
    if o.statusFile.isEmpty { o.statusFile = o.esp + "/status" }
    return o
  }

  static func run(_ args: [String], _ ns: Namespace) throws(Failure) {
    let o = try parse(args)
    switch o.action {
    case .show: try show(o, ns)
    case .commit: try commit(o, ns)
    case .rollback: try rollback(o, ns)
    case .update: try update(o, ns)
    }
  }

  // MARK: The slot record (D204)

  static func name(_ slot: BootSlot.Slot) -> String { slot.name.description }

  static func refusalText(_ why: BootSlot.Refusal) -> String {
    switch why {
    case .noRecord: return "this ESP has no slot record: it holds one system, which a first update with kernel, bootfs and cmdline makes a second of"
    case .trialRunning:
      return "the running system is a trial that isn't committed, so the other slot holds the good system: update --commit it, or update --rollback, first"
    case .notTrial: return "there is no trial to commit: the record says the system is good (update --slots)"
    case .notRunning: return "the trial is staged and not started: the running system is the one it would replace, and can't say the trial is good"
    case .noSpare: return "there is no earlier system to go back to: the other slot holds nothing complete (a trial that failed, or no update yet)"
    case .badTries: return "--tries takes 1 to \(BootSlot.maxTries)"
    }
  }

  /// The record, or nil if the ESP has none. One that isn't a record is what the loader takes it for, none:
  /// it starts slot A, and so does this.
  static func readRecord(_ o: Options, _ ns: Namespace) throws(Failure) -> BootSlot.Record? {
    let here = try entries(o.esp + "/croi", ns)
    guard find("slot", in: here) != nil else { return nil }
    var f: NodeFile
    do throws(NamespaceError) { f = NodeFile(try ns.open(o.esp + "/croi/slot")) } catch { throw Failure("croi/slot: \(error.text)") }
    let bytes: [UInt8]
    do throws(NodeIPC.NodeClient.Failure) { bytes = try f.read(offset: 0, max: BootSlot.Record.size) } catch {
      throw Failure("reading croi/slot: \(why(error))")
    }
    if let record = BootSlot.Record.decode(bytes.span.bytes) { return record }
    say("croi/slot isn't a slot record (bad checksum or version): the loader starts slot a without it, and so it is taken to be none")
    return nil
  }

  /// The record over the old (made if `create`), read back.
  static func writeRecord(_ r: BootSlot.Record, create: Bool, _ o: Options, _ ns: Namespace) throws(Failure) {
    let raw = r.encode()
    var bytes: [UInt8] = []
    for i in 0..<BootSlot.Record.size { bytes.append(raw[i]) }
    let path = o.esp + "/croi/slot"
    var f: NodeFile
    do throws(NamespaceError) { if create { try ns.create(path, kind: .file) }
      f = NodeFile(try ns.open(path)) } catch {
      throw Failure("\(path): \(error.text)")
    }
    do throws(NodeIPC.NodeClient.Failure) {
      try f.write(offset: 0, bytes)
      try f.finish()
    } catch {
      throw Failure("writing \(path): \(why(error))")
    }
    guard try readRecord(o, ns) == r else { throw Failure("\(path) reads back other than it was written") }
  }

  static func describe(_ r: BootSlot.Record?) -> String {
    guard let r else { return "slots: none: this ESP holds one system, in slot a" }
    return "slots: running=\(name(r.booted)) active=\(name(r.active)) good=\(name(r.good)) state=\(r.state.name.description) "
      + "tries=\(r.tries) spare=\(r.spare ? "yes" : "no")"
  }

  static func show(_ o: Options, _ ns: Namespace) throws(Failure) {
    say(describe(try readRecord(o, ns)))
  }

  /// The running trial declared good by hand (the launcher does it at the end of a boot that comes up, D204).
  static func commit(_ o: Options, _ ns: Namespace) throws(Failure) {
    // --if-trial: the launcher's call at the end of a boot that came up; a system that is not a trial running has nothing to commit.
    if o.soft {
      guard let r = try readRecord(o, ns), r.state == .trial, r.booted == r.active else { return }
    }
    switch BootSlot.commit(try readRecord(o, ns)) {
    case .failure(let why): throw Failure(refusalText(why))
    case .success(let committed):
      try writeRecord(committed, create: false, o, ns)
      say("slot \(name(committed.active)) committed: it is the good system, and slot \(name(committed.active.other)) keeps the one before it")
      say(describe(committed))
      say("passed")
    }
  }

  static func rollback(_ o: Options, _ ns: Namespace) throws(Failure) {
    switch BootSlot.rollback(try readRecord(o, ns)) {
    case .failure(let why): throw Failure(refusalText(why))
    case .success(let rolled):
      try writeRecord(rolled.record, create: false, o, ns)
      switch rolled.rolled {
      case .cancelled: say("the staged trial is cancelled: the next boot starts slot \(name(rolled.record.active)) again")
      case .abandoned: say("the trial is given up: the next boot starts slot \(name(rolled.record.active)), the last good system")
      case .switched: say("the next boot starts slot \(name(rolled.record.active)), the system before the last update")
      }
      say(describe(rolled.record))
      say("passed")
    }
  }

  // MARK: An update

  static func update(_ o: Options, _ ns: Namespace) throws(Failure) {
    guard !o.wanted.isEmpty else { throw Failure(usage) }
    let record = try readRecord(o, ns)
    if let record, case .failure(let why) = BootSlot.inactive(record) { throw Failure(refusalText(why)) }
    let inSlot = o.wanted.filter { w in UpdatePlan.slotLabels.contains { NodeIPC.same($0, w.label) } }
    let loader = o.wanted.first { NodeIPC.same($0.label, "loader") }
    if !o.noSlot, !o.inPlace, !inSlot.isEmpty {
      guard inSlot.count == UpdatePlan.slotLabels.count else {
        throw Failure("a slot holds a whole system: give kernel=, bootfs= and cmdline= together (--no-slot replaces some of the running system's files)")
      }
      if try writeSlot(o, record, inSlot, loader, ns) { return }
    }
    // The files of the system the next boot starts, beside the old or over it (D202).
    try replace(o, o.wanted, slotB: record?.active == .b, final: true, ns)
  }

  /// The new system written into the slot that isn't running, and staged as a trial: false if there is no room for it.
  static func writeSlot(
    _ o: Options, _ record: BootSlot.Record?, _ wanted: [(label: String, source: String)], _ loader: (label: String, source: String)?,
    _ ns: Namespace
  ) throws(Failure) -> Bool {
    let base = record ?? BootSlot.single
    guard case .success(let slot) = BootSlot.inactive(base) else { throw Failure(refusalText(.trialRunning)) }
    let slotB = slot == .b
    let croi = o.esp + "/croi"
    let dir = slotB ? croi + "/b" : croi
    let top = try entries(croi, ns)
    let hasDir = !slotB || top.contains { NodeIPC.same($0.name, "b") && $0.qid.kind == .directory }
    var here: [NodeIPC.Stat] = []
    if hasDir { here = try entries(dir, ns) }

    var files: [UpdatePlan.File] = []
    var sources: [String] = []
    for label in UpdatePlan.slotLabels {
      guard let want = wanted.first(where: { NodeIPC.same($0.label, label) }), let place = UpdatePlan.place(label, slotB: slotB) else { continue }
      let size = try sizeOf(want.source, ns)
      guard size > 0 else { throw Failure("\(want.source) is empty") }
      files.append(UpdatePlan.File(label: label, path: place, size: size, old: find(place.last ?? label, in: here)?.size))
      sources.append(want.source)
    }
    guard let room = volumeRoom(ns.readText(o.statusFile) ?? "") else {
      say("no room figures in \(o.statusFile): no second slot is written")
      return false
    }
    let fit = UpdatePlan.slotRoom(files, free: room.free, cluster: room.cluster, margin: 1 << 20)
    guard fit.fits else {
      say("NO SLOT: slot \(name(slot)) needs \(fit.need) bytes and a megabyte over, and the ESP has \(fit.available) to write them in: "
        + "the system the ESP starts is updated as it is (beside the old or IN PLACE) and there is no way back to this one")
      return false
    }
    if record == nil && loader == nil {
      throw Failure("this ESP has no slot record, so its loader may not read one: give loader= in the same update")
    }
    say("slot \(name(slot)) is the one not running: its new system is \(fit.need) bytes of the \(fit.available) there are")

    // A slot being written can't be gone back to.
    if let record, record.spare { try writeRecord(BootSlot.writing(record), create: false, o, ns) }
    if !hasDir {
      do throws(NamespaceError) { try ns.create(dir, kind: .directory) } catch { throw Failure("can't make \(dir): \(error.text)") }
    }
    for (k, f) in files.enumerated() {
      let path = dir + "/" + f.name
      let sum = try copy(sources[k], to: path, create: f.old == nil, size: f.size, ns)
      if f.old != nil {
        do throws(NamespaceError) { try ns.wstat(path, NodeIPC.Wstat(size: f.size)) } catch {
          throw Failure("\(path) can't be cut to \(f.size) bytes: \(error.text): slot \(name(slot)) is damaged, which no boot reads: write it again")
        }
      }
      try verify(path, sum, ns)
      say("\(f.path.joined(separator: "/")): \(f.size) bytes, written and read back whole")
    }
    // The loader, which both slots share, before the record that points at the new slot.
    if let loader { try replace(o, [loader], slotB: false, final: false, ns) }

    guard case .success(let staged) = BootSlot.stage(base, tries: UInt8(o.tries)) else { throw Failure(refusalText(.badTries)) }
    try writeRecord(staged, create: record == nil, o, ns)
    say(describe(staged))
    say("slot \(name(slot)) starts at the next boot, on trial: \(o.tries) start\(o.tries == 1 ? "" : "s"); if the boot comes up it is committed, "
      + "and if it doesn't, slot \(name(slot.other)) starts again")
    say("passed: slot \(name(slot)) written; the new system starts at the next boot")
    return true
  }

  /// The files named, replaced where the next boot reads them (the slot the record says is active): beside the old
  /// and renamed, or over it (D202).
  static func replace(
    _ o: Options, _ wanted: [(label: String, source: String)], slotB: Bool, final: Bool, _ ns: Namespace
  ) throws(Failure) {
    let esp = o.esp, statusFile = o.statusFile
    var inPlaceOnly = o.inPlace

    // The files: where each is now and how big, and the new one's size.
    var targets: [Target] = []
    for label in UpdatePlan.labels {
      guard let want = wanted.first(where: { NodeIPC.same($0.label, label) }) else { continue }
      guard var place = UpdatePlan.place(label, slotB: slotB) else { continue }
      let isLoader = NodeIPC.same(label, "loader")
      // The loader's place is its directory, and its name the one the ESP has there.
      let directory = ([esp] + (isLoader ? place : Array(place.dropLast()))).joined(separator: "/")
      let here = try entries(directory, ns)
      var name = isLoader ? "" : place.last!
      if isLoader {
        // The loader keeps the name the firmware's entry has: the one `.EFI` file of its directory.
        let loaders = here.filter { UpdatePlan.isLoader($0.name) && $0.qid.kind == .file }
        guard loaders.count == 1 else {
          throw Failure("\(directory) has \(loaders.count) files ending .EFI: the update replaces the one the boot entry names")
        }
        name = loaders[0].name
      }
      let size = try sizeOf(want.source, ns)
      guard size > 0 else { throw Failure("\(want.source) is empty") }
      place = (isLoader ? place : Array(place.dropLast())) + [name]
      targets.append(Target(file: UpdatePlan.File(label: label, path: place, size: size,
                                                  old: find(name, in: here)?.size),
                            directory: directory, source: want.source))
    }

    // What an update cut short left: a `.new` beside, or an `.old` where the file has gone.
    for t in targets {
      let here = try entries(t.directory, ns)
      let name = t.file.name
      if find(UpdatePlan.replaced(name), in: here) != nil {
        if find(name, in: here) == nil {
          try rename(t.path + ".old", to: name, ns)
          say("\(t.shown): put back from \(UpdatePlan.replaced(name)), which an update cut short had left")
        } else {
          try remove(t.path + ".old", ns)
        }
      }
      if find(UpdatePlan.staged(name), in: here) != nil { try remove(t.path + ".new", ns) }
    }
    for k in targets.indices {
      let here = try entries(targets[k].directory, ns)
      targets[k].file.old = find(targets[k].file.name, in: here)?.size
    }

    // Where each new copy goes.
    var free: UInt64 = 0, cluster: UInt64 = 4096
    if let room = volumeRoom(ns.readText(statusFile) ?? "") {
      free = room.free
      cluster = room.cluster
    } else {
      say("no room figures in \(statusFile): every file is written in place")
      inPlaceOnly = true
    }
    let margin: UInt64 = 1 << 20
    let files = targets.map { $0.file }
    guard let steps = UpdatePlan.plan(files, free: free, cluster: cluster, margin: margin, inPlaceOnly: inPlaceOnly) else {
      throw Failure("no room on the ESP (\(free) bytes free) for a file that has no old copy to write over")
    }
    say("the ESP has \(free) bytes free")
    for s in steps {
      let name = s.file.path.joined(separator: "/")
      switch s.way {
      case .beside: say("\(name): \(s.file.size) bytes, beside the old (\(UpdatePlan.staged(s.file.name))), then renamed")
      case .inPlace:
        say("\(name): \(s.file.size) bytes, IN PLACE: \(inPlaceOnly ? "asked for" : "no room beside the old"); a cut in this write loses it")
      }
    }

    // Beside: written and read back, the old untouched.
    var staged: [Int] = []
    for (k, s) in steps.enumerated() where s.way == .beside {
      do throws(Failure) {
        let sum = try copy(targets[k].source, to: targets[k].path + ".new", create: true, size: s.file.size, ns)
        staged.append(k)
        try verify(targets[k].path + ".new", sum, ns)
      } catch {
        for j in staged { try? remove(targets[j].path + ".new", ns) }
        throw error
      }
    }
    if !staged.isEmpty { say("\(staged.count) new file\(staged.count == 1 ? "" : "s") beside the old, read back whole") }

    // In place: over the old one, cut to length, read back.
    for (k, s) in steps.enumerated() where s.way == .inPlace {
      let sum = try copy(targets[k].source, to: targets[k].path, create: false, size: s.file.size, ns)
      do throws(NamespaceError) { try ns.wstat(targets[k].path, NodeIPC.Wstat(size: s.file.size)) } catch {
        throw Failure("\(targets[k].path) can't be cut to \(s.file.size) bytes: \(error.text): it is damaged, write it again")
      }
      do throws(Failure) { try verify(targets[k].path, sum, ns) } catch {
        throw Failure("\(error.text): the old copy is gone, write it again")
      }
      say("\(targets[k].shown): written in place, read back whole")
    }

    // The swap: each old file out of the way, its new one in, then the old ones let go.
    var old: [Int] = []
    for k in staged {
      let name = targets[k].file.name
      if targets[k].file.old != nil {
        try rename(targets[k].path, to: UpdatePlan.replaced(name), ns)
        old.append(k)
      }
      try rename(targets[k].path + ".new", to: name, ns)
      say("\(targets[k].shown): renamed into place")
    }
    for k in old { try remove(targets[k].path + ".old", ns) }

    // What the ESP holds now.
    for t in targets {
      let here = try entries(t.directory, ns)
      guard let now = find(t.file.name, in: here), now.size == t.file.size else {
        throw Failure("\(t.shown) isn't \(t.file.size) bytes after the update")
      }
      if find(UpdatePlan.staged(t.file.name), in: here) != nil || find(UpdatePlan.replaced(t.file.name), in: here) != nil {
        throw Failure("\(t.shown) left a .new or .old behind")
      }
    }
    if final { say("passed: \(targets.count) file\(targets.count == 1 ? "" : "s") replaced; the new system starts at the next boot") }
  }
}

