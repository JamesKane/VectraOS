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
    print("swift: mark: no \(path)")
    return false
  }
  var file = FsIPC.FileClient(channel: channel)
  do throws(IPCError<FsIPC.FsError>) {
    try file.setAttribute(FsIPC.Attribute(name: "Program:Executable", kind: 6, value: [executable ? 1 : 0]))
  } catch {
    switch error {
    case .remote(let e): print("swift: mark \(path): fs error \(e.rawValue)")
    case .transport(let s): print("swift: mark \(path): transport \(s.rawValue)")
    case .wire: print("swift: mark \(path): wire")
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

/// Writes `line` to the launcher's ctl: whether it was taken.
func asked(_ ns: Namespace, _ line: String) -> Bool {
  guard var c = try? ns.open("/svc/launcher/ctl") else { return false }
  return (try? c.writeText(line + "\n")) != nil
}

/// Whether the boot's id the app wrote is this boot's: 16 digits, the ones this program has.
func isThisBoot(_ ns: Namespace, _ id: String?) -> Bool {
  guard let id, let mine = ns.getenv("BOOT") else { return false }
  return mine.utf8.count == 16 && id.utf8.elementsEqual((mine + "\n").utf8)
}

/// The second boot of a volume: what was installed on it is found installed,
/// but for what isn't marked to run, and starts with other arguments.
func keptApps(_ ns: Namespace) {
  let deadline = Clock.monotonic() + 30_000_000_000
  while (ns.readText("/svc/launcher/apps") ?? "").utf8.isEmpty, Clock.monotonic() < deadline {
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  let before = ns.readText("/data/va.boot")
  check(asked(ns, "start va two"), "the app the last boot installed starts")
  check(waitFile(ns, "/data/va.args", "va|--fixed|two\n"), "with this boot's arguments")
  check(before.map { $0.utf8.count == 17 } == true && !isThisBoot(ns, before) && isThisBoot(ns, ns.readText("/data/va.boot")),
        "and this boot's id, which isn't the last's")
  check(waitStatus(ns, "va running restarts 0 volume"), "it runs from the volume")
  check(same(ns.readText("/svc/launcher/apps") ?? "", "va\tVolume Test App\trunning\tapp\n"), "and no other app is installed")
}

/// Waits up to 10 s for a line at `path` that holds `part`; the line.
func waitLine(_ ns: Namespace, _ path: String, _ part: String) -> String? {
  let deadline = Clock.monotonic() + 10_000_000_000
  while Clock.monotonic() < deadline {
    for l in (ns.readText(path) ?? "").utf8.split(separator: 0x0A) {
      let line = String(decoding: l, as: UTF8.self)
      if holds(line, part) { return line }
    }
    sleep(until: Clock.monotonic() + 20_000_000)
  }
  return nil
}

/// The number after the word `name` in `line`.
func number(_ line: String, _ name: String) -> Int? {
  let words = line.utf8.split(separator: 0x20)
  for i in words.indices.dropLast() where words[i].elementsEqual(name.utf8) { return Int(String(decoding: words[i + 1], as: UTF8.self)) }
  return nil
}

/// A file read over and over by a thread of its own while a program writes
/// it anew: how many reads there were, and the first that wasn't a whole
/// status (one line, `image ... drawn <n>`; and after a refusal another).
final class StatusReader: @unchecked Sendable {
  let lock = Lock()
  var reads = 0
  var broken: String?
  var ending = false, ended = false

  static func isWhole(_ text: String) -> Bool {
    let lines = text.utf8.split(separator: 0x0A, omittingEmptySubsequences: false)
    guard lines.count == 2 || lines.count == 3, lines[lines.count - 1].isEmpty, lines[0].starts(with: "image ".utf8),
      number(String(decoding: lines[0], as: UTF8.self), "drawn") != nil
    else { return false }
    return lines.count == 2 || lines[1].starts(with: "refused ".utf8)
  }

  func run(_ ns: Namespace, _ path: String) {
    while !lock.withLock({ ending }) {
      let text = ns.readText(path)
      lock.withLock {
        reads += 1
        if broken == nil, text == nil || !StatusReader.isWhole(text!) { broken = text ?? "(not there)" }
      }
    }
    lock.withLock { ended = true }
  }
}

/// Hot reload of an app of the volume (hotreload(2), D195): minimal-hot
/// runs its first image, takes the next with the frames drawn kept, and goes
/// on with that when one comes whose state is laid out another way. The
/// launcher makes the images runnable; the app may make no code itself.
func hotApp(_ ns: Namespace) {
  let app = "/data/apps/vhot", status = app + "/hot.status"
  // As vx reload does it: beside the old one, marked, then renamed in its place.
  // With `other`, its stamp another's.
  func image(_ from: String, other: Bool = false) -> Bool {
    guard var file = try? ns.open("/lib/" + from), var bytes = try? file.readAll() else { return false }
    if other {
      guard let at = stampNote(bytes) else { return false }
      bytes[at + 27] ^= 0x80
    }
    let to = app + "/hot/libminimalframe.so"
    guard put(ns, to + ".new", bytes), mark(ns, to + ".new", executable: true) else { return false }
    if var old = try? ns.open(to) { _ = try? old.remove() }
    return (try? ns.wstat(to + ".new", NodeIPC.Wstat(name: "libminimalframe.so"))) != nil
  }
  guard var program = try? ns.open("/bin/minimal-hot"), let bytes = try? program.readAll() else { return check(false, "minimal-hot is in bootfs") }
  let manifest = "service vhot\nprogram minimal-hot\napp Hot\narg /svc/hot/libminimalframe.so\narg " + status
    + "\nhot\nmount /data fs/volume create\n"
  check((try? ns.create(app, kind: .directory)) != nil && (try? ns.create(app + "/bin", kind: .directory)) != nil
          && (try? ns.create(app + "/hot", kind: .directory)) != nil && put(ns, app + "/manifest", Array(manifest.utf8))
          && put(ns, app + "/grants", Array("fs\n".utf8)) && put(ns, app + "/bin/minimal-hot", bytes)
          && mark(ns, app + "/bin/minimal-hot", executable: true), "an app that hot reloads put on the volume")
  check(image("libminimalframe.so"), "its first image")
  check(asked(ns, "install vhot") && asked(ns, "start vhot"), "it is installed and started")
  check(waitLine(ns, status, "image 1 loads 1 ") != nil, "it runs its first image")
  check(image("libminimalframe2.so"), "the second image, over the first")
  guard let second = waitLine(ns, status, "image 2 loads 2 ") else { return check(false, "it runs the second image") }
  guard let frames = number(second, "frames"), let drawn = number(second, "drawn") else { return check(false, "its status has its frames") }
  check(frames > 1 && drawn == frames, "its state was kept: every frame is counted in it")
  // Its status while images come and go, for whoever reads it meanwhile.
  let reader = StatusReader()
  guard let thread = try? Thread.spawn({ reader.run(ns, status) }) else { return check(false, "a thread to read its status") }
  for n in 3...22 {
    let odd = n % 2 == 1
    check(image(odd ? "libminimalframe.so" : "libminimalframe2.so"), "one image after the other")
    check(waitLine(ns, status, odd ? "image 1 loads " : "image 2 loads ") != nil, "each is taken")
  }
  reader.lock.withLock { reader.ending = true }
  while !reader.lock.withLock({ reader.ended }) { sleep(until: Clock.monotonic() + 5_000_000) }
  _ = thread.release()
  if let broken = reader.broken { print("swift: status read as '" + broken + "'") }
  check(reader.broken == nil && reader.reads > 20, "a reader of its status sees the old one or the new, whole")
  check(image("libminimalframe3.so"), "an image whose state is laid out another way")
  check(waitLine(ns, status, "refused ") != nil && waitLine(ns, status, "image 2 loads 22 ") != nil, "is refused, and the second runs on")
  let said = ns.readText(status) ?? ""
  check(image("libminimalframe3.so"), "the same once more")
  let last = Clock.monotonic() + 10_000_000_000
  while (ns.readText(status) ?? "").utf8.elementsEqual(said.utf8), Clock.monotonic() < last { sleep(until: Clock.monotonic() + 20_000_000) }
  check(!(ns.readText(status) ?? "").utf8.elementsEqual(said.utf8) && waitLine(ns, status, "refused ") != nil, "is refused again, which its status shows")
  check(image("libminimalframe.so", other: true), "an image built for another system")
  check(waitLine(ns, status, "refused libminimalframe.so was built for another system or an older one") != nil && waitLine(ns, status, "image 2 loads 22 ") != nil,
        "is refused, saying so, and the second runs on")
  check(asked(ns, "kill vhot"), "it is killed")
  // (Refused while it still runs.)
  let deadline = Clock.monotonic() + 10_000_000_000
  var out = false
  while !out, Clock.monotonic() < deadline {
    out = asked(ns, "remove vhot")
    if !out { sleep(until: Clock.monotonic() + 20_000_000) }
  }
  check(out, "and taken out")
  if var f = try? ns.open(app + "/manifest") { check((try? f.remove()) != nil, "and the next boot won't find it") }
}

/// Where the stamp's note (linkmap(6)) is in the program `bytes`: its header, two sizes of 8 and type 0x101, then its owner.
func stampNote(_ bytes: [UInt8]) -> Int? {
  let head: [UInt8] = [8, 0, 0, 0, 8, 0, 0, 0, 1, 1, 0, 0, 0x61, 0x74, 0x68, 0x61, 0x6E, 0x6F, 0x72, 0]
  var at = 0
  while at + head.count + 8 <= bytes.count {
    var i = 0
    while i < head.count, bytes[at + i] == head[i] { i += 1 }
    if i == head.count { return at }
    at += 4
  }
  return nil
}

/// The app that runs, but its stamp another's, and with no stamp: each is installed, and refused when it is started.
func staleApps(_ ns: Namespace, _ program: [UInt8], _ app: (String, String, String) -> Bool) {
  guard let at = stampNote(program) else { return check(false, "the program carries the stamp") }
  func refused(_ name: String, _ line: StaticString, _ byte: Int, _ why: StaticString) {
    var other = program
    other[at + byte] ^= 0x80
    let file = "/data/apps/" + name + "/bin/launch-app"
    check(app(name, "service " + name + "\nprogram launch-app\napp Stale\nmount /data fs/volume create\n", "/data/apps/") && put(ns, file, other)
            && mark(ns, file, executable: true) && asked(ns, "install " + name) && asked(ns, "start " + name), why)
    check(waitStatus(ns, line), "is refused, and its status says to build it again")
    check(holds(ns.readText("/svc/launcher/apps") ?? "", name + "\tStale\trebuild\tapp\n"), "and so does the apps' list")
    check((try? ns.open("/data/" + name + ".args")) == nil, "it never ran")
    check(asked(ns, "remove " + name) && mark(ns, file, executable: false), "taken out")
  }
  refused("vstamp", "vstamp rebuild needed: built for another system restarts 0 volume", 27, "an app with another stamp")
  refused("vnone", "vnone rebuild needed: built for another system restarts 0 volume", 9, "an app with none, its note another type")
}

func volumeApps(_ ns: Namespace) {
  func ctl(_ line: String) -> Bool { asked(ns, line) }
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
  check(app("bootfs", "service bootfs\nprogram launch-app\napp A\n") && mark(ns, "/data/apps/bootfs/bin/launch-app", executable: true)
          && !ctl("install bootfs"), "a service of bootfs's is not replaced by an app")
  check(!ctl("start va") && !ctl("start launch-test"), "an app not installed, and a service that is no app, don't start")
  check(apps().utf8.isEmpty, "none of them is listed")

  // Refused: a service its install record doesn't grant it.
  let asks = "service vasks\nprogram launch-app\napp Asks\nmount /data fs/volume create\n"
  check(app("vasks", asks) && mark(ns, "/data/apps/vasks/bin/launch-app", executable: true)
          && put(ns, "/data/apps/vasks/grants", Array("# none\n".utf8)) && !ctl("install vasks"),
        "an app that mounts what it isn't granted is not installed")

  // Marked: installed, listed, started with arguments.
  check(mark(ns, "/data/apps/va/bin/launch-app", executable: true), "the program marked Executable")
  check(ctl("install va"), "installed once marked")
  check(same(apps(), "va\tVolume Test App\tstopped\tapp\n"), "the app is listed, stopped")
  check(hasLine(ns.readText("/svc/launcher/status") ?? "", "va stopped restarts 0 volume"), "its status says it is installed from the volume")
  check(ctl("start va one two"), "start takes arguments")
  check(waitStatus(ns, "va running restarts 0 volume"), "the app from the volume runs")
  check(waitFile(ns, "/data/va.args", "va|--fixed|one|two\n"), "the program sees its manifest's arguments, then those start gave")
  check(isThisBoot(ns, ns.readText("/data/va.boot")), "and the boot's id, as every program does")
  check(same(apps(), "va\tVolume Test App\trunning\tapp\n"), "the app is listed running")
  // Its code is in the trace's map, under its file's path, so its samples have names.
  check(holds(ns.readText("/svc/launcher/trace/procs") ?? "", " /data/apps/va/bin/launch-app\n"), "its code is in trace/procs")

  // The mark taken away: a program no longer allowed to run isn't started
  // again, and can't be installed again.
  check(mark(ns, "/data/apps/va/bin/launch-app", executable: false), "the program unmarked")
  check(ctl("restart va"), "asked to restart")
  check(waitStatus(ns, "va failed restarts 0 volume"), "an app whose program lost its mark doesn't start again")
  check(!ctl("install va"), "and it isn't installed again")
  check(mark(ns, "/data/apps/va/bin/launch-app", executable: true), "the program marked again")

  // Marked, but no program: installed, and its start fails.
  check(app("vtext", "service vtext\nprogram launch-app\napp Text\n")
          && put(ns, "/data/apps/vtext/bin/launch-app", Array("#!/bin/rc\n".utf8))
          && mark(ns, "/data/apps/vtext/bin/launch-app", executable: true) && ctl("install vtext") && ctl("start vtext"),
        "a file that is no program, marked to run")
  check(waitStatus(ns, "vtext failed restarts 0 volume"), "doesn't start")
  check(ctl("remove vtext") && mark(ns, "/data/apps/vtext/bin/launch-app", executable: false), "taken out")
  staleApps(ns, program, app)
  hotApp(ns)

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
  check(waitStatus(ns, "fs running restarts 1"), "fs restarted")
  // Its failed restart, above, is tried again when fs starts: this one is of that instance, or in its place.
  check(ctl("restart va"), "asked to restart again")
  check(waitFile(ns, "/data/va.args", "va|--fixed|one|two\n", seconds: 60), "the app restarts from the new fs, with the arguments it had")
  check(waitStatus(ns, "va running restarts 2 volume") || waitStatus(ns, "va running restarts 1 volume"), "and runs")
  check(ctl("remove va") == false, "a running app isn't taken out")
}
