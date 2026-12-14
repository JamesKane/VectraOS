// SPDX-License-Identifier: BSD-3-Clause

// bin/fatfs [--read-only] [--system] [--bound STATUS] PARTITION ... (fatfs(4)): a FAT32 volume on a
// disk's partition in its namespace (the first of those named to be there),
// served as Node at `volume` in its tree, beside its `status` (D132, D186).
// The volume is fs/fat32's, read and written through sd(3)'s partition
// file and flushed through its unit's ctl; the first partition named that
// holds a FAT32 volume is the one served. Nothing is ever formatted or
// repaired here: a partition that holds no FAT32 volume is an error.
//
// `--system` names the ESP of an installed VectraOS (D202): the first FAT32
// partition of a fixed disk (not a stick, `sdU`) that holds the loader the
// installer put at `EFI/vectra` and `croi/kernel.elf` and `croi/bootfs.img`,
// which the installer writes, so the partition it booted from is the one found
// without the installer recording its place.

import IPC
import Node
import Sys
#if canImport(Fat32)
import Fat32
#endif

let usage = "usage: fatfs [--read-only] [--system] [--bound STATUS] PARTITION ..."

/// Whether `text` starts with `prefix`, by bytes.
func starts(_ text: String, with prefix: String) -> Bool {
  let t = Array(text.utf8), p = Array(prefix.utf8)
  return t.count >= p.count && t[0..<p.count].elementsEqual(p)
}

/// The partitions of the disk `unit` (`/dev/sdN0`), from its ctl's `part` lines, but `data`.
func partitions(of unit: String, _ ns: Namespace) -> [String] {
  var out: [String] = []
  for line in (ns.readText(unit + "/ctl") ?? "").utf8.split(separator: 0x0A) {
    let words = line.split(separator: 0x20).map { String(decoding: $0, as: UTF8.self) }
    guard words.count == 4, NodeIPC.same(words[0], "part"), !NodeIPC.same(words[1], "data") else { continue }
    out.append(unit + "/" + words[1])
  }
  return out
}

/// Whether `partition` holds a FAT32 volume with the files of an installed system (D202).
func holdsSystem(_ partition: String, unit: String, _ ns: Namespace) -> Bool {
  guard let channel = try? ns.open(partition).takeChannel() else { return false }
  let sector = sectorSize(ns.readText(unit + "/ctl") ?? "")
  guard let device = try? NodeFatDevice(channel, ctl: nil, sectorSize: sector),
        var volume = try? Volume(device, readOnly: true) else { return false }
  func directory(_ parent: Entry, _ name: String) -> Entry? {
    guard let e = (try? volume.lookup(parent, Array(name.utf8))) ?? nil, e.isDirectory else { return nil }
    return e
  }
  func file(_ parent: Entry, _ name: String) -> Bool {
    guard let e = (try? volume.lookup(parent, Array(name.utf8))) ?? nil else { return false }
    return !e.isDirectory
  }
  let root = volume.root
  guard let croi = directory(root, "croi"), file(croi, "kernel.elf"), file(croi, "bootfs.img"),
        let efi = directory(root, "EFI"), directory(efi, "vectra") != nil else { return false }
  return true
}

/// The ESP of the installed system, once devmgr has bound its disk: nil if no partition of a fixed disk is one.
func systemEsp(_ ns: Namespace) -> String? {
  guard let all = try? ns.list("/dev", fields: NodeIPC.Fields.size) else { return nil }
  for s in all where starts(s.name, with: "sd") && !starts(s.name, with: "sdU") && s.qid.kind == .directory {
    let unit = "/dev/" + s.name
    for p in partitions(of: unit, ns) where holdsSystem(p, unit: unit, ns) { return p }
  }
  return nil
}

/// The sector size sd(3)'s `geometry` line says, 512 if none does.
func sectorSize(_ ctl: String) -> Int {
  for line in ctl.utf8.split(separator: 0x0A) {
    let words = line.split(separator: 0x20)
    guard words.count == 3, words[0].elementsEqual("geometry".utf8) else { continue }
    var n = 0
    for b in words[2] {
      guard b >= 0x30, b <= 0x39 else { return 512 }
      n = n * 10 + Int(b - 0x30)
    }
    return n > 0 ? n : 512
  }
  return 512
}

/// `--system` where no fixed disk has an installed system's ESP (an image started by `vx remote boot`
/// or from a stick): the service answers, so the images that use it start, with a `status` that says
/// so and no `volume`, which the cpu server's optional mount leaves out (D202).
func serveNoSystem(_ start: Startup) -> Never {
  do throws(Status) {
    let dispatcher = try IPCDispatcher()
    let tree = NodeTree(dispatcher: dispatcher)
    tree.text("status", read: { "no ESP of an installed system on a fixed disk\n" })
    print("fatfs: no ESP of an installed system on a fixed disk")
    guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
    try tree.serve(export)
    try dispatcher.run()
  } catch {
    Process.fail("can't serve: \(error)")
  }
  Process.fail("ended")
}

@main struct FatfsProgram {
  static func main() {
    let start = Startup.current
    var paths: [String] = []
    var readOnly = false, system = false
    var bound: String?
    var args = start.args.dropFirst()
    while let arg = args.popFirst() {
      if NodeIPC.same(arg, "--read-only") {
        readOnly = true
      } else if NodeIPC.same(arg, "--system") {
        system = true
      } else if NodeIPC.same(arg, "--bound") {
        guard let b = args.popFirst() else { Process.fail(usage) }
        bound = b
      } else {
        paths.append(arg)
      }
    }
    guard !paths.isEmpty || system else { Process.fail(usage) }
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    // devmgr binds disks a moment into the boot: the partitions are waited
    // for, up to 10 s, and the first there is the volume's. With --bound,
    // devmgr's status is waited for first, until its last line says it has
    // bound its devices, as fs does.
    // `--system`: the installed system's ESP, looked for among the fixed disks (D202).
    var opened: Handle?, path = paths.first ?? "the installed system's ESP"
    var giveUp = Clock.monotonic() + 10_000_000_000
    if let bound {
      while Clock.monotonic() < giveUp {
        let lines = (ns.readText(bound) ?? "").utf8.split(separator: 0x0A)
        // `bound N unanswered 0`: every driver has answered.
        if let last = lines.last, last.starts(with: "bound ".utf8), last.reversed().starts(with: " unanswered 0".utf8.reversed()) {
          break
        }
        sleep(until: Clock.monotonic() + 10_000_000)
      }
      // The disks are bound: an installed system's ESP is there now or isn't (D202), a partition named gets its 10 s.
      giveUp = Clock.monotonic() + (system ? 2_000_000_000 : 10_000_000_000)
    }
    while opened == nil {
      if system, let found = systemEsp(ns) { paths = [found] }
      for p in paths where opened == nil {
        opened = try? ns.open(p).takeChannel()
        if opened != nil { path = p }
      }
      if opened == nil {
        guard Clock.monotonic() < giveUp else {
          if system { serveNoSystem(start) }
          Process.fail("no partition \(paths.joined(separator: " or "))")
        }
        sleep(until: Clock.monotonic() + (system ? 250_000_000 : 10_000_000))
      }
    }
    let channel = opened!
    // The unit's ctl beside it, where its barriers go as `flush` (sd(3)).
    let unit = path.utf8.lastIndex(of: 0x2F).map { String(decoding: path.utf8[..<$0], as: UTF8.self) } ?? "."
    let ctl = try? ns.open(unit + "/ctl").takeChannel()
    let sector = sectorSize(ns.readText(unit + "/ctl") ?? "")
    let device: NodeFatDevice
    let volume: Volume<NodeFatDevice>
    do throws(FatError) {
      device = try NodeFatDevice(channel, ctl: ctl, sectorSize: sector)
      volume = try Volume(device, readOnly: readOnly)
    } catch {
      Process.fail("no FAT32 volume on \(path): \(error)")
    }
    do throws(Status) {
      // The volume on a dispatcher and thread of its own; the tree's waits
      // for it are in channels.
      let disk = try IPCDispatcher()
      let service = FatService(volume, device: path, dispatcher: disk, writable: !readOnly)
      let ends = try Channel.create()
      try service.serve(ends.b, at: service.root)
      _ = try Thread.spawn {
        do throws(Status) { try disk.run() } catch { Process.fail("the volume's dispatcher: \(error)") }
      }.release()
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { service.status })
      _ = tree.mount("volume", ends.a, removeWhenGone: false)
      print("fatfs: \(path): \(volume.wasDirty ? "dirty, " : "")\(readOnly ? "read-only" : "read-write")")
      guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error)")
    }
  }
}
