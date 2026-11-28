// SPDX-License-Identifier: BSD-3-Clause

// bin/fatfs [--read-only] PARTITION ... (fatfs(4)): a FAT32 volume on a
// disk's partition in its namespace (the first of those named to be there),
// served as Node at `volume` in its tree, beside its `status` (D132, D186).
// The volume is fs/fat32's, read and written through sd(3)'s partition
// file and flushed through its unit's ctl; the first partition named that
// holds a FAT32 volume is the one served. Nothing is ever formatted or
// repaired here: a partition that holds no FAT32 volume is an error.

import IPC
import Node
import Sys

let usage = "usage: fatfs [--read-only] PARTITION ..."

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

@main struct FatfsProgram {
  static func main() {
    let start = Startup.current
    var paths: [String] = []
    var readOnly = false
    for arg in start.args.dropFirst() {
      if NodeIPC.same(arg, "--read-only") { readOnly = true } else { paths.append(arg) }
    }
    guard !paths.isEmpty else { Process.fail(usage) }
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    // devmgr binds disks a moment into the boot: the partitions are waited
    // for, up to 10 s, and the first there is the volume's.
    var opened: Handle?, path = paths[0]
    let giveUp = Clock.monotonic() + 10_000_000_000
    while opened == nil {
      for p in paths where opened == nil {
        opened = try? ns.open(p).takeChannel()
        if opened != nil { path = p }
      }
      if opened == nil {
        guard Clock.monotonic() < giveUp else { Process.fail("no partition \(paths.joined(separator: " or "))") }
        sleep(until: Clock.monotonic() + 10_000_000)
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
