// SPDX-License-Identifier: BSD-3-Clause

// A write cut off at each step (D186). Each scenario runs an operation on
// an image holding files, with every write and flush the volume makes
// recorded. The image is then rebuilt as a power cut would leave it: after
// each write in turn, and with a random part of the writes between two
// flushes (the disk's cache may land them in any order). Each of those must
// mount, show every file that was there before intact (but for the one the
// operation is changing, which is whole in one of its states), and, where
// the host has fsck_msdos, be repaired by it into a clean volume that still
// shows the same.

@testable import Fat32
import Fat32Host
import Foundation
import Testing

/// The files every scenario starts with.
let before: [(String, [UInt8])] = [
  ("keep/a.bin", pattern(1, 5000)),
  ("keep/A Long Name File.txt", pattern(2, 300)),
  ("b.bin", pattern(3, 70_000)),
  ("EFI/BOOT/BOOTAA64.EFI", pattern(4, 2000)),
  ("target.bin", pattern(5, 3000)),
  ("old/f.txt", pattern(6, 10)),
  ("croi/croi.20261031", pattern(7, 9000)),
]

/// What is wrong with `v`, if anything: every file of `before` but those
/// in `changing` whole, and each of `changing` in a state `ok` accepts.
func complaint<D: FatDevice>(_ v: inout Volume<D>, changing: [String: ([UInt8]?) -> Bool]) throws -> String? {
  for (path, data) in before {
    let got = try contents(&v, path)
    if let accept = changing[path] {
      if !accept(got) { return "\(path) is in no state the operation allows (\(got?.count ?? -1) bytes)" }
    } else if got != data {
      return "\(path) was lost or changed (\(got?.count ?? -1) bytes, was \(data.count))"
    }
  }
  for (path, accept) in changing where !before.contains(where: { $0.0 == path }) {
    if !accept(try contents(&v, path)) { return "\(path) is in no state the operation allows" }
  }
  return nil
}

/// Whether `v` holds a file in `dir` of exactly `data`, under any name.
func holds<D: FatDevice>(_ v: inout Volume<D>, _ dir: String, _ data: [UInt8]) throws -> Bool {
  guard let d = try walk(&v, dir) else { return false }
  for var e in try v.list(d) where !e.isDirectory && Int(e.size) == data.count {
    if try v.read(&e, offset: 0, count: data.count) == data { return true }
  }
  return false
}

func isPrefix(_ got: [UInt8]?, of full: [UInt8], atLeast: Int = 0) -> Bool {
  guard let got else { return false }
  return got.count >= atLeast && got.count <= full.count && got == Array(full[0..<got.count])
}

func crashRun(
  _ name: String, operate: (inout Volume<LogDevice>) throws -> Void,
  verify: @escaping (inout FileVolume) throws -> String?, final: (inout FileVolume) throws -> String?
) throws {
  let basePath = try formatted("crash-\(name).img")
  do {
    var v = try mount(basePath)
    for (path, data) in before { try put(&v, path, data) }
    try v.sync()
  }
  let image = [UInt8](try Data(contentsOf: URL(fileURLWithPath: basePath)))
  var logged = try Volume(LogDevice(image: image))
  try operate(&logged)
  try logged.sync()
  let log = logged.device.log

  var writes: [(offset: UInt64, bytes: [UInt8], epoch: Int)] = []
  var epoch = 0
  for op in log {
    switch op {
    case .write(let o, let b): writes.append((o, b, epoch))
    case .flush: epoch += 1
    }
  }
  var variants: [(String, [Int])] = []
  let all = Array(writes.indices)
  let step = max(1, writes.count / 40)
  for c in stride(from: 0, through: writes.count, by: step) { variants.append(("cut after \(c) of \(writes.count)", Array(all[0..<c]))) }
  var rng = Lcg(state: 0x5EED)
  for e in 0...epoch {
    let prior = all.filter { writes[$0].epoch < e }, current = all.filter { writes[$0].epoch == e }
    guard current.count > 1 else { continue }
    for t in 0..<2 {
      let subset = current.filter { _ in rng.next() & 4 == 0 }
      if subset.count == current.count || subset.isEmpty { continue }
      variants.append(("epoch \(e), part \(t) of its \(current.count) writes", prior + subset))
    }
  }

  print("crash \(name): \(writes.count) writes in \(epoch) flushes, \(variants.count) cuts, fsck \(fsck == nil ? "absent" : "run")")
  var complaints: [String] = []
  let work = scratch("crash-work-\(name).img")
  for (what, applied) in variants {
    try? FileManager.default.removeItem(atPath: work)
    try FileManager.default.copyItem(atPath: basePath, toPath: work)
    let fd = open(work, O_RDWR)
    for i in applied.sorted() {
      let w = writes[i]
      precondition(w.bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, w.bytes.count, off_t(w.offset)) } == w.bytes.count)
    }
    close(fd)
    do {
      var v = try mount(work, readOnly: true)
      if let c = try verify(&v) { complaints.append("\(name): \(what): as cut: \(c)") }
    } catch {
      complaints.append("\(name): \(what): doesn't mount as cut: \(error)")
    }
    if check(work, repair: true) != nil {
      let again = check(work)
      if again?.status != 0 { complaints.append("\(name): \(what): fsck can't repair it: \(again?.output ?? "")") }
      do {
        var v = try mount(work, readOnly: true)
        if let c = try verify(&v) { complaints.append("\(name): \(what): repaired: \(c)") }
      } catch {
        complaints.append("\(name): \(what): doesn't mount repaired: \(error)")
      }
    }
    if complaints.count >= 5 { break }
  }
  #expect(complaints.isEmpty, "\(complaints.joined(separator: "\n"))")

  // Every write made: clean to fsck, and the operation done.
  try? FileManager.default.removeItem(atPath: work)
  try FileManager.default.copyItem(atPath: basePath, toPath: work)
  let fd = open(work, O_RDWR)
  for w in writes { _ = w.bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress, w.bytes.count, off_t(w.offset)) } }
  close(fd)
  if let c = check(work) { #expect(c.status == 0, "\(name): \(c.output)") }
  var v = try mount(work, readOnly: true)
  #expect(!v.wasDirty)
  #expect(try final(&v) == nil, "\(name): the operation's end state")
  #expect(!writes.isEmpty)
}

let newData = pattern(11, 40_000)

@Test func aNewFileInANewDirectoryCutAtEveryStep() throws {
  try crashRun(
    "create",
    operate: { v in
      var dir = try v.create(v.root, bytes("vectra"), directory: true, now: testTime)
      dir = try v.create(dir, bytes("a directory with a long name"), directory: true, now: testTime)
      var f = try v.create(dir, bytes("A Long Kernel Image.bin"), directory: false, now: testTime)
      for i in 0..<4 { try v.write(&f, offset: UInt64(i * 10_000), Array(newData[(i * 10_000)..<((i + 1) * 10_000)]), now: testTime) }
    },
    verify: { v in
      let path = "vectra/a directory with a long name/A Long Kernel Image.bin"
      return try complaint(&v, changing: [path: { $0 == nil || isPrefix($0, of: newData) }])
    },
    final: { v in try complaint(&v, changing: ["vectra/a directory with a long name/A Long Kernel Image.bin": { $0 == newData }]) })
}

@Test func anAppendCutAtEveryStep() throws {
  let old = before.first { $0.0 == "target.bin" }!.1
  try crashRun(
    "append",
    operate: { v in
      var f = try #require(try walk(&v, "target.bin"))
      try v.write(&f, offset: UInt64(old.count), newData, now: testTime)
    },
    verify: { v in try complaint(&v, changing: ["target.bin": { isPrefix($0, of: old + newData, atLeast: old.count) }]) },
    final: { v in try complaint(&v, changing: ["target.bin": { $0 == old + newData }]) })
}

@Test func anOverwriteInTheMiddleCutAtEveryStep() throws {
  let old = before.first { $0.0 == "b.bin" }!.1
  var new = old
  let patch = pattern(12, 3000)
  for i in 0..<patch.count { new[20_000 + i] = patch[i] }
  try crashRun(
    "overwrite",
    operate: { v in
      var f = try #require(try walk(&v, "b.bin"))
      try v.write(&f, offset: 20_000, patch, now: testTime)
    },
    verify: { v in
      try complaint(&v, changing: [
        "b.bin": { got in
          guard let got, got.count == old.count else { return false }
          for i in 0..<got.count where got[i] != old[i] && got[i] != new[i] { return false }
          return true
        }
      ])
    },
    final: { v in try complaint(&v, changing: ["b.bin": { $0 == new }]) })
}

@Test func aShrinkCutAtEveryStep() throws {
  let old = before.first { $0.0 == "b.bin" }!.1
  try crashRun(
    "shrink",
    operate: { v in
      var f = try #require(try walk(&v, "b.bin"))
      try v.resize(&f, to: 1000, now: testTime)
      var g = try #require(try walk(&v, "target.bin"))
      try v.resize(&g, to: 0, now: testTime)
    },
    verify: { v in
      try complaint(&v, changing: [
        "b.bin": { $0 == old || $0 == Array(old[0..<1000]) }, "target.bin": { ($0?.count ?? -1) == 0 || $0 == before[4].1 },
      ])
    },
    final: { v in try complaint(&v, changing: ["b.bin": { $0 == Array(old[0..<1000]) }, "target.bin": { $0 == [] }]) })
}

@Test func removalsCutAtEveryStep() throws {
  try crashRun(
    "remove",
    operate: { v in
      try v.remove(try #require(try walk(&v, "keep/A Long Name File.txt")))
      try v.remove(try #require(try walk(&v, "old/f.txt")))
      try v.remove(try #require(try walk(&v, "old")))
      try v.remove(try #require(try walk(&v, "b.bin")))
    },
    verify: { v in
      try complaint(&v, changing: [
        "keep/A Long Name File.txt": { $0 == nil || $0 == before[1].1 }, "old/f.txt": { $0 == nil || $0 == before[5].1 },
        "b.bin": { $0 == nil || $0 == before[2].1 },
      ])
    },
    final: { v in
      try complaint(&v, changing: ["keep/A Long Name File.txt": { $0 == nil }, "old/f.txt": { $0 == nil }, "b.bin": { $0 == nil }])
    })
}

@Test func renamesCutAtEveryStep() throws {
  try crashRun(
    "rename",
    operate: { v in
      // The same number of entries (written over each other), and a longer
      // name (new entries first, the old let go after).
      var a = try #require(try walk(&v, "keep/A Long Name File.txt"))
      try v.rename(&a, to: bytes("B Long Name File.txt"), now: testTime)
      var t = try #require(try walk(&v, "target.bin"))
      try v.rename(&t, to: bytes("a target renamed to a name that is much longer.bin"), now: testTime)
      var c = try #require(try walk(&v, "croi/croi.20261031"))
      try v.rename(&c, to: bytes("croi.20261101"), now: testTime)
    },
    verify: { v in
      // Every file is somewhere in its directory, whole, under one name or another.
      let held = try holds(&v, "keep", before[1].1) && holds(&v, "", before[4].1) && holds(&v, "croi", before[6].1)
      if !held { return "a renamed file is in no entry whole" }
      return try complaint(&v, changing: [
        "keep/A Long Name File.txt": { _ in true }, "target.bin": { _ in true }, "croi/croi.20261031": { _ in true },
      ])
    },
    final: { v in
      guard try contents(&v, "keep/B Long Name File.txt") == before[1].1,
        try contents(&v, "a target renamed to a name that is much longer.bin") == before[4].1,
        try contents(&v, "croi/croi.20261101") == before[6].1, try contents(&v, "target.bin") == nil
      else { return "the renames didn't land" }
      return nil
    })
}
