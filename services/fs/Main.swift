// SPDX-License-Identifier: BSD-3-Clause

// bin/fs [--format LABEL] [--encrypt] [--check] [--daily HH:MM] [--bound STATUS]
// PARTITION ... (fs(4)): a Taisce volume on a disk's partition in its
// namespace, the first of those named that holds one (`/dev/sdZ0/data`,
// ramdisk(4)'s), or with --bound, the first named once devmgr's STATUS
// says it has bound its devices, so a disk bound later still wins; served
// at `volume` in its tree, beside its snapshots at `snap`, `send` and
// `receive` (S2, D153), `ctl` and `status`. With --format, if none
// does, the first with nothing on it gets one labelled LABEL, its UUID from
// the kernel's CPRNG (Choice.swift: a partition on a read-only disk, or one that
// holds something else, is passed over, and never written); with --encrypt, an encrypted one (D153 §3), made when the first
// `unlock` on `ctl` gives its passphrase, and a plain volume is refused. A
// volume that can't be mounted is said why in `status`, and fs stays up. An
// encrypted volume is
// mounted once `unlock` gives a passphrase one of its slots takes, or one
// is typed at the console's prompt (kbdfs's cons, Opening.swift), or a swarm
// slot's member answers for it through /net. Until
// then the tree answers, and walks into `volume`, `snap`, `send` and
// `receive` wait in their channels, whose other ends the volume's thread
// serves once it has mounted the volume. With --check, every invariant of
// the volume is checked once it is mounted (FileSystem.check, what fsck
// checks) by that thread before it answers a request, so the launcher
// hears the service at once however long the check takes; the result is
// said on the console and in `status`. With --daily, a snapshot is taken
// each day at HH:MM UTC, by a thread asleep until then.

import Fs
import FsServer
import IPC
import Node
import Sd
import Sys
import Taisce

/// A check's failure, in words (Taisce's errors carry no strings).
func words(_ e: TaisceError) -> String {
  switch e {
  case .io(let status): "an I/O error (\(status))"
  case .corrupt(let c):
    switch c {
    case .superblockLayout: "the superblock's layout"
    case .bitmapSize, .bitmapChecksum: "the free-space bitmap"
    case .node: "a tree's node"
    case .checksum(let block): "a checksum, block \(block)"
    case .catalog, .inode, .directory, .extent, .attribute, .index, .journal: "the catalog's records"
    case .fileSystem: "the file system's invariants"
    case .leakedBlocks: "blocks in use that no tree holds, or held twice"
    case .tree: "a tree's order, bounds, depth or fill"
    }
  default: "an error the check doesn't expect"
  }
}

let usage = "usage: fs [--format LABEL] [--encrypt] [--check] [--daily HH:MM] [--bound STATUS] PARTITION ..."

/// HH:MM as nanoseconds into a day, or nil.
func dayTime(_ text: String) -> Int64? {
  let b = Array(text.utf8)
  guard b.count == 5, b[2] == 0x3A, b.indices.allSatisfy({ $0 == 2 || (b[$0] >= 0x30 && b[$0] <= 0x39) }) else { return nil }
  let h = Int64(b[0] - 0x30) * 10 + Int64(b[1] - 0x30), m = Int64(b[3] - 0x30) * 10 + Int64(b[4] - 0x30)
  guard h < 24, m < 60 else { return nil }
  return (h * 60 + m) * 60_000_000_000
}

/// Nanoseconds from now until the day's next `at` (UTC).
func untilNext(_ at: Int64) -> Int64 {
  let day: Int64 = 86_400_000_000_000
  let into = Clock.realtime() % day
  let wait = (at - into + day) % day
  return wait == 0 ? day : wait
}

/// The disk a partition's file is on: `/dev/sdF0` of `/dev/sdF0/taisce`.
func unit(_ path: String) -> String {
  path.utf8.lastIndex(of: 0x2F).map { String(decoding: path.utf8[..<$0], as: UTF8.self) } ?? "."
}

/// Stays up with no volume to serve, as for one that won't mount: `status` says `why`, `ctl` takes a `sync` alone, and calls in `volume`, where `/data`
/// is mounted, fail (Unmounted.swift).
func serveNone(_ start: Startup, _ why: String) -> Never {
  do throws(Status) {
    let dispatcher = try IPCDispatcher()
    let tree = NodeTree(dispatcher: dispatcher)
    tree.text("status", read: { "volume failed\ndevice none\nerror \(why)\n" })
    tree.text("ctl", read: { "" }, write: { (line: String) throws(NodeError) in try FsService.controlWithoutVolume(line) })
    let volume = try IPCDispatcher()
    for name in ["volume", "snap", "send", "receive"] {
      let ends = try Channel.create()
      try Unmounted.serve(ends.b, on: volume)
      tree.mount(name, ends.a, removeWhenGone: false)
    }
    _ = try Thread.spawn { volume.run() }.release()
    guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
    try tree.serve(export)
    dispatcher.run()
  } catch {
    Process.fail("can't serve: \(error.rawValue)")
  }
  Process.fail("the dispatcher ended")
}

@main struct FsProgram {
  static func main() {
    let start = Startup.current
    var paths: [String] = [], label: String?, encrypt = false, check = false, daily: Int64?, bound: String?
    var args = start.args.dropFirst()
    while let arg = args.popFirst() {
      if NodeIPC.same(arg, "--format") {
        guard let l = args.popFirst() else { Process.fail(usage) }
        label = l
      } else if NodeIPC.same(arg, "--encrypt") {
        encrypt = true
      } else if NodeIPC.same(arg, "--check") {
        check = true
      } else if NodeIPC.same(arg, "--daily") {
        guard let t = args.popFirst(), let at = dayTime(t) else { Process.fail(usage) }
        daily = at
      } else if NodeIPC.same(arg, "--bound") {
        guard let b = args.popFirst() else { Process.fail(usage) }
        bound = b
      } else {
        paths.append(arg)
      }
    }
    guard !paths.isEmpty else { Process.fail(usage) }
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(start) } catch { Process.fail("no namespace") }
    // devmgr binds disks a moment into the boot: the partitions are waited
    // for, up to 10 s, and the first there is the volume's. With --bound,
    // devmgr's status is waited for first, until its last line says it has
    // bound its devices, so the order named decides, not the order bound.
    // Then the partitions that are there are asked for their disks' ctl, and
    // one is chosen; with none, fs says so and serves no volume.
    let giveUp = Clock.monotonic() + 10_000_000_000
    var bus = false
    if let bound {
      while !bus, Clock.monotonic() < giveUp {
        let lines = (ns.readText(bound) ?? "").utf8.split(separator: 0x0A)
        // `bound N unanswered 0`: every driver has answered.
        if let last = lines.last, last.starts(with: "bound ".utf8), last.reversed().starts(with: " unanswered 0".utf8.reversed()) {
          bus = true
        } else {
          sleep(until: Clock.monotonic() + 10_000_000)
        }
      }
    }
    var places: [VolumeChoice.Place] = []
    while true {
      for p in paths where (try? ns.open(p)) != nil {
        places.append(VolumeChoice.Place(path: p, control: SdControl.read(unit(p), in: ns)))
      }
      if !places.isEmpty || bus || Clock.monotonic() >= giveUp { break }
      sleep(until: Clock.monotonic() + 10_000_000)
    }
    let chosen = VolumeChoice.choose(places, formatting: label != nil, contents: { path in
      guard let file = try? SdFile(path, in: ns) else { return .other }
      return VolumeChoice.contents(of: file)
    }, passed: { path, why in print("fs: passed over \(path): \(why)") })
    guard let chosen else {
      let named = paths.joined(separator: " or ")
      print("fs: no volume on \(named), so none is served")
      serveNone(start, "no volume on " + named)
    }
    let path = chosen.path
    // The partition twice: the second for the file cache's pager (D131).
    let partition: NodeDevice
    do throws(NamespaceError) { partition = NodeDevice(try SdFile(path, in: ns), reader: try SdFile(path, in: ns)) } catch {
      Process.fail("can't open \(path)")
    }
    // The newest superblock, read before any key is known: whether there
    // is a volume, and whether it is encrypted. A failure is said, and fs
    // stays up.
    var probe = VolumeDevice(partition)
    var found: Superblock? = nil
    var unmountable: String? = nil
    if !chosen.format {
      do throws(TaisceError) { found = try Volume.newestSuperblock(&probe) } catch { unmountable = "no volume: " + words(error) }
    }
    unmountable = unmountable ?? Opening.refusal(found: found, encrypt: encrypt)
    let encrypted = unmountable == nil && (found.map { $0.keybag != nil } ?? encrypt)
    let (name, volumeLabel) = (path, label ?? "")
    do throws(Status) {
      let opening = try Opening(keybag: found?.keybag, encrypted: encrypted, device: path)
      // A locked volume's passphrase is asked for on the console too,
      // through kbdfs (its manifest's `mount /mnt/kbdfs kbdfs optional`).
      if encrypted {
        if let cons = try? ns.open("/mnt/kbdfs/cons").takeChannel(),
          let consctl = try? ns.open("/mnt/kbdfs/consctl").takeChannel()
        {
          let raw = (cons.release(), consctl.release())
          _ = try Thread.spawn { opening.prompt(cons: Handle(raw: raw.0), consctl: Handle(raw: raw.1)) }.release()
        } else {
          print("fs: \(path): encrypted, and no console to ask on: write `unlock PASSPHRASE` to its ctl")
        }
      }
      // And its swarm slots' members, through /net (`mount /net net/net
      // optional`).
      if opening.asksSwarm {
        if (try? ns.open("/net")) != nil {
          _ = try Thread.spawn { opening.askSwarm(ns) }.release()
        } else {
          print("fs: \(path): no /net to ask its swarm slots' members through")
        }
      }
      let volume = try IPCDispatcher()
      // The tree's channels into the volume, served once it is mounted.
      let root = try Channel.create(), snap = try Channel.create()
      let send = try Channel.create(), receive = try Channel.create()
      let ends = (root.b.release(), snap.b.release(), send.b.release(), receive.b.release())
      if let why = unmountable {
        opening.failed(why)
        for end in [ends.0, ends.1, ends.2, ends.3] { try Unmounted.serve(Handle(raw: end), on: volume) }
        _ = try Thread.spawn { volume.run() }.release()
      } else {
      _ = try Thread.spawn {
        var key: VolumeKey? = nil, keybag: Keybag? = nil
        if encrypted { (key, keybag) = opening.waitForKey() }
        // The volume's nodes are cached up to a 64th of the RAM (as FreeBSD
        // sizes its vnodes and ZFS its cache from it), and never below the
        // store's default.
        let cacheBytes = Swift.max(Store<VolumeDevice>.defaultCacheBytes, Int(Load.frames.total * 4096 / 64))
        let device = { VolumeDevice(partition, sealing: key.map { Sealing($0) }) }
        var made: FileSystem<VolumeDevice>? = nil
        if chosen.format {
          guard let uuid = try? CPRNG.draw(count: 16) else { Process.fail("no random bytes") }
          do throws(TaisceError) {
            made = try FileSystem.format(device(), label: Array(volumeLabel.utf8), uuid: uuid, now: FsService.now,
                                         keybag: keybag, cacheBytes: cacheBytes)
          } catch {
            opening.failed("can't format: " + words(error))
          }
        } else {
          made = opening.mount(device, cacheBytes: cacheBytes, words: words)
        }
        guard let fs = made.take() else {
          for end in [ends.0, ends.1, ends.2, ends.3] { try? Unmounted.serve(Handle(raw: end), on: volume) }
          volume.run()
          return
        }
        let service: FsService
        do throws(Status) {
          service = try FsService(fs, device: name, dispatcher: volume, checked: check ? "check running" : "",
                                  pager: partition.readsConcurrently, key: key)
          try service.serveRoot(Handle(raw: ends.0))
          try service.serveSnapshots(Handle(raw: ends.1))
          try service.serveSend(Handle(raw: ends.2))
          try service.serveReceive(Handle(raw: ends.3))
        } catch {
          Process.fail("can't serve: \(error.rawValue)")
        }
        opening.serving(service)
        print("fs: \(name): " + (chosen.format ? "made a volume" : "mounted the volume"))
        if let daily {
          _ = try? Thread.spawn {
            while true {
              sleep(until: Clock.monotonic() + untilNext(daily))
              try? service.control("snap")
            }
          }.release()
        }
        // The check first, on the thread that alone touches the volume:
        // requests wait for it in their channels.
        if check {
          let t0 = Clock.monotonic()
          let result = service.checkVolume()
          let checked = result.map { "check FAILED: " + words($0) }
            ?? "check passed, \(service.nodes) nodes, \((Clock.monotonic() - t0) / 1_000_000) ms"
          service.setChecked(checked)
          print("fs: \(name): \(checked)")
        }
        volume.run()
        Process.fail("the volume's dispatcher ended")
      }.release()
      }
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { opening.status })
      tree.text("ctl", read: { "" }, write: { (line: String) throws(NodeError) in try opening.control(line) })
      tree.mount("volume", root.a, removeWhenGone: false)
      tree.mount("snap", snap.a, removeWhenGone: false)
      tree.mount("send", send.a, removeWhenGone: false)
      tree.mount("receive", receive.a, removeWhenGone: false)
      guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
      try tree.serve(export)
      dispatcher.run()
    } catch {
      Process.fail("can't serve: \(error.rawValue)")
    }
  }
}
