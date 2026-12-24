// SPDX-License-Identifier: BSD-3-Clause

// bin/fatfs [--read-only] [--system] [--bound STATUS] PARTITION ... (fatfs(4)): a FAT32 volume on a
// disk's partition in its namespace (the first of those named to be there),
// served as Node at `volume` in its tree, beside its `status` (D132, D186).
// The volume is fs/fat32's, read and written through sd(3)'s partition
// file and flushed through its unit's ctl; the first partition named that
// holds a FAT32 volume is the one served. Nothing is ever formatted or
// repaired here: a partition that holds no FAT32 volume is an error, and a
// volume on a read-only disk is served read-only.
//
// `--system` names the ESP of an installed VectraOS (D202): the first FAT32
// partition of a fixed disk (not a stick, `sdU`) that holds the loader the
// installer put at `EFI/vectra` and `croi/kernel.elf` and `croi/bootfs.img`,
// which the installer writes, so the partition it booted from is the one found
// without the installer recording its place.

import Fat32
import FatFsServer
import IPC
import Node
import Sd
import Sys

let usage = "usage: fatfs [--read-only] [--system] [--bound STATUS] PARTITION ..."

/// Whether `text` starts with `prefix`, by bytes.
func starts(_ text: String, with prefix: String) -> Bool {
  let t = Array(text.utf8), p = Array(prefix.utf8)
  return t.count >= p.count && t[0..<p.count].elementsEqual(p)
}

/// Whether `partition` holds a FAT32 volume with the files of an installed system (D202).
func holdsSystem(_ partition: String, _ ns: Namespace) -> Bool {
  guard let data = try? SdFile(partition, in: ns),
        var volume = try? Volume(NodeFatDevice(data), readOnly: true) else { return false }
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
    guard let control = SdControl.read(unit, in: ns) else { continue }
    for part in control.partitions where !NodeIPC.same(part.name, "data") {
      let path = unit + "/" + part.name
      if holdsSystem(path, ns) { return path }
    }
  }
  return nil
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
    Process.fail("can't serve: status \(error.rawValue)")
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
    var opened: SdFile?, path = paths.first ?? "the installed system's ESP"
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
        opened = try? SdFile(p, in: ns)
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
    let device = NodeFatDevice(opened!)
    // The disk's own word counts too (sd(3)).
    let writable = !readOnly && !device.readOnly
    let volume: Volume<NodeFatDevice>
    do throws(FatError) {
      volume = try Volume(device, readOnly: !writable)
    } catch {
      Process.fail("no FAT32 volume on \(path): \(error.text)")
    }
    do throws(Status) {
      // The volume on a dispatcher and thread of its own; the tree's waits
      // for it are in channels.
      let disk = try IPCDispatcher()
      let service = FatService(volume, device: path, dispatcher: disk, writable: writable)
      let ends = try Channel.create()
      try service.serve(ends.b, at: service.root)
      _ = try Thread.spawn {
        do throws(Status) { try disk.run() } catch { Process.fail("the volume's dispatcher: status \(error.rawValue)") }
      }.release()
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { service.status })
      _ = tree.mount("volume", ends.a, removeWhenGone: false)
      print("fatfs: \(path): \(volume.wasDirty ? "dirty, " : "")\(writable ? "read-write" : readOnly ? "read-only" : "read-only (its disk is)")")
      guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
      try tree.serve(export)
      try dispatcher.run()
    } catch {
      Process.fail("can't serve: status \(error.rawValue)")
    }
  }
}
