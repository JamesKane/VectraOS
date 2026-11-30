// SPDX-License-Identifier: BSD-3-Clause

// bin/update [--esp DIR] [--status FILE] [--in-place] LABEL=SOURCE ... (update(8), D202):
// the installed system's loader, kernel, bootfs or command line, replaced on
// its ESP, which the esp service serves (fatfs(4)) at DIR, `/mnt/esp`, to the
// cpu server's sessions only. A new copy is written as `NAME.new` beside the old
// where the ESP has the room (UpdatePlan decides), summed as it is read from the
// source and read back from the volume, and swapped in by renames; where there
// is no room it is written over the old, which is said. Nothing else on the ESP
// is read or written but the files named: other systems' files, and the
// loader's directory, stay as they are.

import IPC
import Node
import Sys
#if canImport(UpdatePlan)
import UpdatePlan
#endif

struct Failure: Error {
  let text: String
  init(_ text: String) { self.text = text }
}

func say(_ text: String) { print("update: " + text) }

let usage = "usage: update [--esp DIR] [--status FILE] [--in-place] kernel|bootfs|cmdline|loader=SOURCE ..."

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
      to = NodeFile(create ? try ns.create(target, kind: .file) : try ns.open(target))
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

  static func run(_ args: [String], _ ns: Namespace) throws(Failure) {
    var esp = "/mnt/esp", statusFile = "/svc/esp/status", inPlaceOnly = false
    var wanted: [(label: String, source: String)] = []
    var i = 0
    while i < args.count {
      let a = args[i]
      if NodeIPC.same(a, "--esp") || NodeIPC.same(a, "--status") {
        guard i + 1 < args.count else { throw Failure(usage) }
        if NodeIPC.same(a, "--esp") { esp = args[i + 1] } else { statusFile = args[i + 1] }
        i += 2
        continue
      }
      if NodeIPC.same(a, "--in-place") {
        inPlaceOnly = true
        i += 1
        continue
      }
      let parts = a.utf8.split(separator: 0x3D, maxSplits: 1).map { String(decoding: $0, as: UTF8.self) }
      guard parts.count == 2, UpdatePlan.labels.contains(where: { NodeIPC.same($0, parts[0]) }) else {
        throw Failure("\(a): not kernel=, bootfs=, cmdline= or loader= and a source file")
      }
      guard !wanted.contains(where: { NodeIPC.same($0.label, parts[0]) }) else { throw Failure("\(parts[0]) twice") }
      wanted.append((parts[0], parts[1]))
      i += 1
    }
    guard !wanted.isEmpty else { throw Failure(usage) }

    // The files: where each is now and how big, and the new one's size.
    var targets: [Target] = []
    for label in UpdatePlan.labels {
      guard let want = wanted.first(where: { NodeIPC.same($0.label, label) }) else { continue }
      guard var place = UpdatePlan.place(label) else { continue }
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
    say("passed: \(targets.count) file\(targets.count == 1 ? "" : "s") replaced; the new system starts at the next boot")
  }
}

@main struct UpdateProgram {
  static func main() {
    let start = Startup.current
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    do throws(Failure) {
      try Update.run(Array(start.args.dropFirst()), ns)
    } catch {
      Process.fail("FAILED: " + error.text)
    }
  }
}
