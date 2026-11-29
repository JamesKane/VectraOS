// SPDX-License-Identifier: BSD-3-Clause

// bin/install-check (launcher.until=install-check): the system boot-install
// installed, once it has come up from its own boot entry. It is in the
// installed system's bootfs only (the stick's has the installer), so its
// lines show that this is the installed system and not the stick. fs
// serves a Taisce volume on the partition the installer made, at
// /dev/sdN0/taisce; this writes a file there and reads it back, and says
// which disk fs found it on.

import Node
import Sys

nonisolated(unsafe) var failures = 0

func check(_ condition: Bool, _ name: String) {
  print("install-check: \(condition ? "ok" : "FAILED"): \(name)")
  if !condition { failures += 1 }
}

func lines(_ text: String) -> [String] { text.utf8.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self) } }

func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where Array(t[i..<(i + p.count)]) == p { return true }
  return false
}

@main struct InstallCheck {
  static func main() {
    let ns: Namespace
    do throws(NamespaceError) {
      ns = try Namespace(Startup.current)
    } catch {
      print("install-check: FAILED: no namespace")
      Process.exit(code: 1)
    }
    print("install-check: the installed system is up")
    // fs's volume, once it answers.
    var mounted = false
    let deadline = Clock.monotonic() + 60_000_000_000
    while !mounted, Clock.monotonic() < deadline {
      mounted = (try? ns.list("/data")) != nil
      if !mounted { sleep(until: Clock.monotonic() + 100_000_000) }
    }
    check(mounted, "fs serves a volume at /data")
    let status = ns.readText("/svc/fs/status") ?? ""
    for l in lines(status) { print("install-check: fs: \(l)") }
    check(holds(status, "device /dev/sdN0/taisce"), "fs's volume is on the NVMe disk's taisce partition")
    check(!holds(status, "volume locked"), "the volume is mounted")
    // A file through it; one from an earlier boot of this system is there already.
    let text = Array("installed by install(8)".utf8)
    if var old = try? ns.open("/data/install-check"), let held = try? old.read(offset: 0, max: 64), held == text {
      print("install-check: the volume held the file written at the last boot")
      _ = try? old.remove()
    }
    var wrote = false
    if var f = try? ns.create("/data/install-check", kind: .file) {
      wrote = (try? f.write(offset: 0, text)) == UInt32(text.count)
    }
    check(wrote, "a file is written to /data")
    var back: [UInt8] = []
    if var f = try? ns.open("/data/install-check") { back = (try? f.read(offset: 0, max: 64)) ?? [] }
    check(back == text, "and read back")
    // The file is on the disk before the test ends: a snapshot commits the volume.
    // (fs's thread takes it, and `status` says when.)
    var taken = false
    if ns.writeText("/svc/fs/ctl", "snap\n") {
      let until = Clock.monotonic() + 20_000_000_000
      while !taken, Clock.monotonic() < until {
        taken = holds(ns.readText("/svc/fs/status") ?? "", " taken")
        if !taken { sleep(until: Clock.monotonic() + 50_000_000) }
      }
    }
    check(taken, "the volume is committed (a snapshot is taken)")
    print("install-check: \(failures == 0 ? "passed" : "\(failures) failed")")
    Process.exit(code: failures == 0 ? 0 : 1)
  }
}
