// SPDX-License-Identifier: BSD-3-Clause

// bin/launch-test's apps on the volume (D188): a program is put on fs(4)'s
// volume with its manifest, installed and started with arguments through the
// launcher's ctl, runs, and runs again from the volume after fs restarts;
// what isn't marked Executable, what is outside `apps/` and what asks for
// more than an app may are each refused.

import Fs
import IPC
import Node
import Sys

/// `bytes` written to a new file at `path` of `ns` (replacing one).
func put(_ ns: Namespace, _ path: String, _ bytes: [UInt8]) -> Bool {
  if var old = try? ns.open(path) { _ = try? old.remove() }
  guard var file = try? ns.create(path, kind: .file) else { return false }
  var at = 0
  while at < bytes.count {
    let end = Swift.min(at + NodeIPC.maxIO, bytes.count)
    guard (try? file.write(offset: UInt64(at), Array(bytes[at..<end]))) != nil else { return false }
    at = end
  }
  return true
}

/// Marks the file at `path` Executable (a boolean attribute, true), or not.
func mark(_ ns: Namespace, _ path: String, executable: Bool) -> Bool {
  guard let channel = try? ns.connect(path) else {
    print("launch-test: mark: no \(path)")
    return false
  }
  var file = FsIPC.FileClient(channel: channel)
  do throws(IPCError<FsIPC.FsError>) {
    try file.setAttribute(FsIPC.Attribute(name: "Program:Executable", kind: 6, value: [executable ? 1 : 0]))
  } catch {
    switch error {
    case .remote(let e): print("launch-test: mark \(path): fs error \(e.rawValue)")
    case .transport(let s): print("launch-test: mark \(path): transport \(s.rawValue)")
    case .wire: print("launch-test: mark \(path): wire")
    }
    return false
  }
  return true
}

/// Waits up to `seconds` for the launcher's status to have `line`.
func waitStatus(_ ns: Namespace, _ line: StaticString, seconds: Int64 = 10) -> Bool {
  let deadline = Clock.monotonic() + seconds * 1_000_000_000
  while Clock.monotonic() < deadline {
    if hasLine(ns.readText("/svc/launcher/status") ?? "", line) { return true }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  return false
}

/// Waits up to `seconds` for the file at `path` to read as `text`.
func waitFile(_ ns: Namespace, _ path: String, _ text: StaticString, seconds: Int64 = 10) -> Bool {
  let deadline = Clock.monotonic() + seconds * 1_000_000_000
  while Clock.monotonic() < deadline {
    if let now = ns.readText(path), same(now, text) { return true }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  return false
}

func volumeApps(_ ns: Namespace) {
  func ctl(_ line: String) -> Bool {
    guard var c = try? ns.open("/svc/launcher/ctl") else { return false }
    return (try? c.writeText(line + "\n")) != nil
  }
  func apps() -> String { ns.readText("/svc/launcher/apps") ?? "" }
  // The launcher makes `apps` on the volume once it answers.
  var there = false
  for _ in 0..<500 where !there {
    there = (try? ns.open("/data/apps")) != nil
    if !there { sleep(until: Clock.monotonic() + 20_000_000) }
  }
  check(there, "the launcher makes apps on the volume")
  guard var source = try? ns.open("/bin/launch-app"), let program = try? source.readAll(), program.count > 1000 else {
    return check(false, "the program to install is in bootfs")
  }
  func app(_ name: String, _ manifest: String, in base: String = "/data/apps/") -> Bool {
    (try? ns.create(base + name, kind: .directory)) != nil && (try? ns.create(base + name + "/bin", kind: .directory)) != nil
      && put(ns, base + name + "/manifest", Array(manifest.utf8))
      && put(ns, base + name + "/grants", Array("fs\n".utf8))
      && put(ns, base + name + "/bin/launch-app", program)
  }
  let manifest = "service va\nprogram launch-app\napp Volume Test App\nmount /data fs/volume create\narg --fixed\n"
  check(app("va", manifest), "an app put on the volume: its manifest and its program")
  check(app("vbad", "service vbad\nprogram launch-app\napp Bad\nresource mmio\n")
          && mark(ns, "/data/apps/vbad/bin/launch-app", executable: true), "an app that asks for hardware, marked to run")
  check(app("outside", "service outside\nprogram launch-app\napp Outside\n", in: "/data/")
          && mark(ns, "/data/outside/bin/launch-app", executable: true), "an app beside apps, marked to run")

  // Refused: not marked Executable (copied bytes aren't a program), asking
  // for hardware, outside the apps' directory.
  check(!ctl("install va"), "a program not marked Executable is not installed")
  check(!ctl("install vbad"), "an app that asks for hardware is not installed")
  check(!ctl("install outside") && !ctl("install ../outside") && !ctl("install apps/va") && !ctl("install ..")
          && !ctl("install nothing"), "what is outside the apps' directory, or isn't there, is not installed")
  check(app("a", "service a\nprogram launch-app\napp A\n") && mark(ns, "/data/apps/a/bin/launch-app", executable: true)
          && !ctl("install a"), "a service of bootfs's is not replaced by an app")
  check(!ctl("start va") && !ctl("start launch-test"), "an app not installed, and a service that is no app, don't start")
  check(apps().utf8.isEmpty, "none of them is listed")

  // Marked: installed, listed, started with arguments.
  check(mark(ns, "/data/apps/va/bin/launch-app", executable: true), "the program marked Executable")
  check(ctl("install va"), "installed once marked")
  check(same(apps(), "va\tVolume Test App\tstopped\tapp\n"), "the app is listed, stopped")
  check(hasLine(ns.readText("/svc/launcher/status") ?? "", "va stopped restarts 0 volume"), "its status says it is installed from the volume")
  check(ctl("start va one two"), "start takes arguments")
  check(waitStatus(ns, "va running restarts 0 volume"), "the app from the volume runs")
  check(waitFile(ns, "/data/va.args", "va|--fixed|one|two\n"), "the program sees its manifest's arguments, then those start gave")
  check(same(apps(), "va\tVolume Test App\trunning\tapp\n"), "the app is listed running")

  // The mark taken away: a program no longer allowed to run isn't started
  // again, and can't be installed again.
  check(mark(ns, "/data/apps/va/bin/launch-app", executable: false), "the program unmarked")
  check(ctl("restart va"), "asked to restart")
  check(waitStatus(ns, "va failed restarts 0 volume"), "an app whose program lost its mark doesn't start again")
  check(!ctl("install va"), "and it isn't installed again")
  check(mark(ns, "/data/apps/va/bin/launch-app", executable: true), "the program marked again")

  // fs restarts: what is installed stays, and starts from the new fs.
  if var f = try? ns.open("/data/va.args") { _ = try? f.remove() }
  // What is on the volume is committed first: the RAM disk keeps what was.
  var committed = false
  if let channel = try? ns.connect("/data") {
    var volume = FsIPC.DirectoryClient(channel: channel)
    committed = (try? volume.sync()) != nil
  }
  check(committed, "the volume committed")
  check(ctl("kill fs"), "ctl kills fs")
  check(waitStatus(ns, "fs running restarts 2"), "fs restarted")
  // (Its failed restart, above, is tried again when fs starts, so this is
  // its third start.)
  check(ctl("restart va") && waitStatus(ns, "va running restarts 2 volume"), "the app restarts from the new fs")
  check(waitFile(ns, "/data/va.args", "va|--fixed|one|two\n"), "with the arguments it had")
  check(ctl("remove va") == false, "a running app isn't taken out")
}
