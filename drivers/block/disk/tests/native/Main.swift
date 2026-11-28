// SPDX-License-Identifier: BSD-3-Clause

// bin/disk-test: disk(1) on another system's disk (D185), run by the
// launcher (launcher.until=disk-test) in boot-disk, where the virtio-blk
// disk at /dev/sdF0 starts as vx disk made it. The test first gives it
// another system's table: three partitions of types that aren't ours, with
// bytes of their own at their ends, and free space after them. Then disk,
// the program's own code (lib/DiskTool.swift), makes `taisce` in that free
// space, and the test checks that the other partitions' entries and bytes
// are what they were, that sd(3) serves the new partition after the
// re-read and that its bytes are the disk's; that a rename is refused
// its re-read while a partition is open and is made once it is closed; and
// that a delete frees the space. It exits 0 if every check passed.

import Node
import Sd
import Sys

nonisolated(unsafe) var failures = 0

func check(_ condition: Bool, _ name: String) {
  print("disk-test: \(condition ? "ok" : "FAILED"): \(name)")
  if !condition { failures += 1 }
}

func contains(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}

/// `count` bytes from a generator seeded by `seed`.
func pattern(_ seed: UInt64, _ count: Int) -> [UInt8] {
  var x = seed &* 0x9E37_79B9_7F4A_7C15 | 1
  return (0..<count).map { _ in
    x ^= x << 13; x ^= x >> 7; x ^= x << 17
    return UInt8(truncatingIfNeeded: x >> 24)
  }
}

func put(_ f: inout NodeIPC.NodeClient, _ offset: UInt64, _ bytes: [UInt8]) -> Bool {
  var at = 0
  while at < bytes.count {
    let n = Swift.min(NodeIPC.maxIO, bytes.count - at)
    guard let wrote = try? f.write(offset: offset + UInt64(at), Array(bytes[at..<(at + n)])), Int(wrote) == n else {
      return false
    }
    at += n
  }
  return true
}

func get(_ f: inout NodeIPC.NodeClient, _ offset: UInt64, _ count: Int) -> [UInt8]? {
  var out: [UInt8] = []
  while out.count < count {
    guard let part = try? f.read(offset: offset + UInt64(out.count), max: UInt32(Swift.min(NodeIPC.maxIO, count - out.count))),
      !part.isEmpty
    else { return nil }
    out += part
  }
  return out
}

/// The command's words after the disk's name, space between.
func said_words(_ args: [String]) -> String {
  var out = ""
  for w in args.dropFirst() { out += (out.isEmpty ? "" : " ") + w }
  return out
}

/// Names, a space between (Embedded Swift prints no array).
func text(_ names: [String]) -> String {
  var out = ""
  for n in names { out += (out.isEmpty ? "" : " ") + n }
  return out
}

/// Whether two lists of names are the same (String's `==` needs Unicode tables tier 0 doesn't link).
func sameNames(_ a: [String], _ b: [String]) -> Bool {
  guard a.count == b.count else { return false }
  for i in a.indices where !NodeIPC.same(a[i], b[i]) { return false }
  return true
}

func names(_ ns: Namespace, _ dir: String) -> [String] { ((try? ns.list(dir)) ?? []).map { $0.name } }

/// Runs disk on `dir`, with its output printed, and what it said; nil if it failed (the failure printed).
func disk(_ ns: Namespace, _ args: [String]) -> (said: [String], failure: String?) {
  var said: [String] = []
  do throws(DiskFailure) {
    try DiskTool.run(args, in: ns) { said.append($0) }
  } catch {
    print("disk-test: disk \(said_words(args)): \(error.text)")
    return (said, error.text)
  }
  for l in said { print("disk-test: disk \(said_words(args)): \(l)") }
  return (said, nil)
}

@main struct DiskTest {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) { ns = try Namespace(Startup.current) } catch {
      print("disk-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    let dir = "/dev/sdF0"
    let deadline = Clock.monotonic() + 60_000_000_000
    while Clock.monotonic() < deadline, !names(ns, "/dev").contains(where: { NodeIPC.same($0, "sdF0") }) {
      sleep(until: Clock.monotonic() + 100_000_000)
    }
    guard var data = try? ns.open(dir + "/data"), var ctl = try? ns.open(dir + "/ctl"),
      let geometry = try? ctl.readText()
    else {
      check(false, "\(dir) is served")
      Process.exit(code: 1)
    }
    check(contains(geometry, "geometry 524288 512"), "\(dir) is the 256 MiB disk of 512-byte sectors")
    let sectors: UInt64 = 524288
    let mib: UInt64 = 2048

    // Another system's table: an EFI partition, a basic data one and a UFS one.
    let basic = GPT.guid("ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")!
    let ufs = GPT.guid("516e7cb6-6ecf-11d6-8ff8-00022d09712b")!
    let parts = [GPT.Partition(name: "EFI System", sectors: 16 * mib, type: GPT.efiType),
                 GPT.Partition(name: "Basic data", sectors: 64 * mib, type: basic),
                 GPT.Partition(name: "freebsd-ufs", sectors: 16 * mib, type: ufs)]
    guard let laid = try? GPT.layout(parts, sectors: sectors) else {
      check(false, "the layout is made")
      Process.exit(code: 1)
    }
    var n: UInt8 = 0x40
    guard let writes = try? GPT.table(parts, sectors: sectors, guid: {
      n += 1
      return [UInt8](repeating: n, count: 16)
    }) else {
      check(false, "the table is made")
      Process.exit(code: 1)
    }
    var wrote = true
    for w in writes { wrote = put(&data, w.offset, w.bytes) && wrote }
    // Bytes of each partition's own, at its start and its end.
    var samples: [(offset: UInt64, bytes: [UInt8])] = []
    for (i, p) in laid.enumerated() {
      samples.append((p.first * 512, pattern(UInt64(i) + 1, 65536)))
      samples.append(((p.last + 1) * 512 - 65536, pattern(UInt64(i) + 11, 65536)))
    }
    for s in samples { wrote = put(&data, s.offset, s.bytes) && wrote }
    check(wrote, "another system's table and partitions' bytes are written")
    check((try? ctl.writeText("flush")) != nil, "they are flushed")
    var reread = false
    while Clock.monotonic() < deadline, !reread {
      if (try? ctl.writeText("reread")) != nil { reread = true } else { sleep(until: Clock.monotonic() + 50_000_000) }
    }
    check(reread, "sd reads the table again")
    check(sameNames(names(ns, dir), ["ctl", "data", "EFI System", "Basic data", "freebsd-ufs"]),
          "sd serves the other system's partitions: \(text(names(ns, dir)))")

    // What the other system's table and bytes are, before.
    func table(_ f: inout NodeIPC.NodeClient) -> GPT.Table? {
      GPT.Table.read(sectorSize: 512, sectors: sectors) { sector, count in get(&f, sector * 512, count * 512) }
    }
    guard let before = table(&data), let entriesBefore = get(&data, 2 * 512, 3 * 128) else {
      check(false, "the table reads back")
      Process.exit(code: 1)
    }
    check(before.used.count == 3 && before.used[1].type == basic && before.used[2].type == ufs,
          "the table reads back: three partitions of other types")
    let freeBefore = before.free()
    check(freeBefore.count == 1 && freeBefore[0].first == laid[2].last + 1, "free space is after them, from \(freeBefore.first?.first ?? 0)")

    // disk lists, and makes `taisce` in the rest.
    let listed = disk(ns, [dir])
    check(listed.failure == nil && listed.said.count == 5 && contains(listed.said[0], "524288 sectors of 512 bytes")
          && contains(listed.said[4], "free "), "disk lists three partitions and the free space")
    let made = disk(ns, [dir, "create", "taisce", "taisce", "rest"])
    check(made.failure == nil && made.said.count == 1 && contains(made.said[0], "part 4 taisce \(laid[2].last + 1) \(sectors - 34) "),
          "disk makes taisce in the free space")

    // The other partitions' entries and bytes are as they were.
    guard let after = table(&data), let entriesAfter = get(&data, 2 * 512, 3 * 128) else {
      check(false, "the table reads back after")
      Process.exit(code: 1)
    }
    check(after.used.count == 4 && NodeIPC.same(after.used[3].name, "taisce") && after.used[3].type == GPT.taisceType
          && after.used[3].first == laid[2].last + 1 && after.used[3].last == sectors - 34, "the table has taisce")
    check(GPT.same(Array(after.used.prefix(3)), before.used), "the other partitions' entries are the same")
    check(entriesAfter == entriesBefore, "their entries' bytes, unique GUIDs and attributes are the same")
    var same = true
    for s in samples { same = get(&data, s.offset, s.bytes.count) == s.bytes && same }
    check(same, "the other partitions' bytes are the same")

    // sd serves it after the re-read, and what is written to it is the disk's.
    check(sameNames(names(ns, dir), ["ctl", "data", "EFI System", "Basic data", "freebsd-ufs", "taisce"]),
          "sd serves taisce: \(text(names(ns, dir)))")
    let size = (sectors - 34 - (laid[2].last + 1) + 1) * 512
    do {
      guard var f = try? ns.open(dir + "/taisce") else {
        check(false, "taisce opens")
        Process.exit(code: 1)
      }
      check((try? f.stat(fields: NodeIPC.Fields.size).size) == size, "taisce is the rest of the disk, \(size) bytes")
      let head = pattern(101, 65536), tail = pattern(102, 65536)
      check(put(&f, 0, head) && put(&f, size - 65536, tail), "its first and last 64 KiB are written")
      check(get(&f, 0, 65536) == head && get(&f, size - 65536, 65536) == tail, "they read back")
      check(get(&data, (laid[2].last + 1) * 512, 65536) == head
            && get(&data, (sectors - 34 + 1) * 512 - 65536, 65536) == tail, "and are the disk's, where the table says")
    }
    same = true
    for s in samples { same = get(&data, s.offset, s.bytes.count) == s.bytes && same }
    check(same, "the other partitions' bytes are the same after writing taisce")

    // A rename with the partition open: written, not read, and said so.
    var refused = false
    do {
      guard var held = try? ns.open(dir + "/taisce"), (try? held.stat(fields: 0)) != nil else {
        check(false, "taisce opens again")
        Process.exit(code: 1)
      }
      let named = disk(ns, [dir, "name", "taisce", "taisce2"])
      refused = named.failure.map { contains($0, "while a partition is open") } ?? false
      check(refused, "a rename's re-read is refused while a partition is open")
      check(NodeIPC.same(table(&data)?.used.last?.name ?? "", "taisce2"), "the table has the new name")
      check(NodeIPC.same(names(ns, dir).last ?? "", "taisce"), "sd still serves the old one")
      _ = (try? held.read(offset: 0, max: 16)) != nil
    }
    // Closed, the re-read is made (the unit learns of the close on its own thread).
    reread = false
    while Clock.monotonic() < deadline, !reread {
      if (try? ctl.writeText("reread")) != nil { reread = true } else { sleep(until: Clock.monotonic() + 50_000_000) }
    }
    check(reread && sameNames(names(ns, dir), ["ctl", "data", "EFI System", "Basic data", "freebsd-ufs", "taisce2"]),
          "closed, sd reads the table again: \(text(names(ns, dir)))")

    // Delete: its space is free again, and the others are as they were.
    let gone = disk(ns, [dir, "delete", "taisce2"])
    check(gone.failure == nil, "disk deletes taisce2")
    check(sameNames(names(ns, dir), ["ctl", "data", "EFI System", "Basic data", "freebsd-ufs"]), "sd no longer serves it")
    let last = table(&data)
    check(GPT.same(last?.used ?? [], before.used) && last?.free() == freeBefore, "the table is the other system's again")
    same = true
    for s in samples { same = get(&data, s.offset, s.bytes.count) == s.bytes && same }
    check(same, "the other partitions' bytes are still the same")
    // What disk refuses.
    check(disk(ns, [dir, "create", "x", "taisce", "100G"]).failure != nil, "a size past the free space is refused")
    check(disk(ns, [dir, "create", "EFI System", "taisce", "1M"]).failure != nil, "a name in use is refused")
    check(disk(ns, [dir, "delete", "nothing"]).failure != nil, "a partition that isn't there isn't deleted")

    print("disk-test: \(failures == 0 ? "passed" : "\(failures) failed")")
    Process.exit(code: failures == 0 ? 0 : 1)
  }
}
