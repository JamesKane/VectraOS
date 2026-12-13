// SPDX-License-Identifier: BSD-3-Clause

// Apps installed on the volume (D188), hosted: what a manifest there may
// ask for, `install`, `start` with arguments and `remove`, through the
// launcher's ctl. bin/launch-test checks the same natively, against fs.

import IPC
import Launch
import Node
import Testing

/// What a volume of apps holds: each app's manifest, and which programs
/// are allowed to run (the launcher's source reads both from fs).
final class FakeVolume: @unchecked Sendable {
  let lock = Lock()
  var manifests: [(String, String)] = []
  var runnable: [String] = []
  /// The services every app here is granted (its install record).
  var granted: [String] = []

  var source: AppSource {
    AppSource(
      manifest: { [self] (app: String) throws(LaunchError) -> String in
        guard let text = lock.withLock({ manifests.first { $0.0 == app }?.1 }) else {
          throw LaunchError("apps/\(app)/manifest: not found", kind: .notFound)
        }
        return text
      },
      program: { [self] (app: String, program: String) throws(LaunchError) -> ProgramEntry in
        guard lock.withLock({ runnable.contains(app + "/" + program) }) else {
          throw LaunchError("apps/\(app)/bin/\(program) isn't marked Executable", kind: .denied)
        }
        return treeProgram
      },
      allowed: { [self] (app: String, program: String) throws(LaunchError) in
        guard lock.withLock({ runnable.contains(app + "/" + program) }) else {
          throw LaunchError("apps/\(app)/bin/\(program) isn't marked Executable", kind: .denied)
        }
      },
      grants: { [self] (_: String) throws(LaunchError) -> [String] in lock.withLock { granted } })
  }
}

/// Waits until the launcher's status has a line that starts `prefix`.
func waitForPrefix(_ l: Launcher, _ prefix: String, ms: Int = 60_000) -> Bool {
  for _ in 0..<(ms / 5) {
    if l.status.split(separator: "\n").contains(where: { $0.hasPrefix(prefix) }) { return true }
    sleep(until: Clock.monotonic() + 5_000_000)
  }
  return false
}

let volumeApp = "service va\nprogram tree\nexport\napp Volume App\n"

/// An app on the volume may ask for what a program needs and no more: not
/// hardware, boot data, the launcher's tree, programs' jobs, memory that
/// runs, or a service's job; and it is an `app`, named as its directory.
@Test func anAppOnTheVolumeAsksForLess() throws {
  func problem(_ text: String, app: String = "va") throws -> String {
    try Manifest(file: "apps/\(app)/manifest", text: text).volumeProblem(app: app, granted: ["fs", "espresso"]).map { "\($0)" } ?? "ok"
  }
  #expect(try problem(volumeApp) == "ok")
  #expect(try problem(volumeApp + "use env\nmount /data fs/volume create\nrestart on-failure\nenv A=b\narg x\n") == "ok")
  // Its icon is a file in its own directory, never another's.
  #expect(try problem(volumeApp + "icon mine.icon\n") == "ok")
  #expect(throws: LaunchError.self) { _ = try Manifest(file: "apps/va/manifest", text: volumeApp + "icon ../vb/x.icon\n") }
  #expect(throws: LaunchError.self) { _ = try Manifest(file: "apps/va/manifest", text: volumeApp + "icon ..\n") }
  #expect(try problem(volumeApp + "resource mmio\n") == "apps/va/manifest:5: 'resource' isn't allowed in an app on the volume")
  #expect(try problem(volumeApp + "programs\n") == "apps/va/manifest:5: 'programs' isn't allowed in an app on the volume")
  #expect(try problem(volumeApp + "reload\n") == "apps/va/manifest:5: 'reload' isn't allowed in an app on the volume")
  // `hot` is the app's own directory of images, which the launcher makes runnable (D195), not a right.
  #expect(try problem(volumeApp + "hot\n") == "ok")
  #expect(try problem(volumeApp + "hot images\nreload\n") == "apps/va/manifest:6: 'reload' isn't allowed in an app on the volume")
  #expect(try problem(volumeApp + "launcher\n") == "apps/va/manifest:5: 'launcher' isn't allowed in an app on the volume")
  #expect(try problem(volumeApp + "bootdata\n") == "apps/va/manifest:5: 'bootdata' isn't allowed in an app on the volume")
  #expect(try problem(volumeApp + "early\n") == "apps/va/manifest:1: 'early' isn't allowed in an app on the volume")
  #expect(try problem(volumeApp + "notegroup fs\n") == "apps/va/manifest:5: 'notegroup' isn't allowed in an app on the volume")
  // The ESP's tree is the cpu server's alone (D202): the loader, the kernel and the system are written there.
  #expect(try problem(volumeApp + "use esp\n") == "apps/va/manifest:5: 'esp' (a guarded service) isn't allowed in an app on the volume")
  #expect(try problem(volumeApp + "mount /mnt/esp esp/volume create\n")
            == "apps/va/manifest:5: 'esp' (a guarded service) isn't allowed in an app on the volume")
  #expect(try problem(volumeApp + "use espresso\n") == "ok")
  #expect(try problem("service va\nprogram tree\n") == "apps/va/manifest:1: an app on the volume needs 'app'")
  #expect(try problem(volumeApp, app: "vb") == "apps/vb/manifest:1: service 'va' in the directory of app 'vb'")
  #expect(try problem("service va\nprogram ../x\napp V\n") == "apps/va/manifest:2: bad program name '../x'")
}

/// `hot [DIR]` names one directory of the app's own, `hot` by default; a second
/// `hot`, a path and `..` are refused.
@Test func hotNamesTheAppsImageDirectory() throws {
  #expect(try Manifest(file: "m", text: volumeApp + "hot\n").hotDirectory == "hot")
  #expect(try Manifest(file: "m", text: volumeApp + "hot images\n").hotDirectory == "images")
  #expect(try Manifest(file: "m", text: volumeApp).hotLine == 0)
  #expect(try Manifest(file: "m", text: volumeApp + "hot images\n").hotLine == 5)
  for bad in ["hot a/b\n", "hot ..\n", "hot a b\n", "hot\nhot\n"] {
    #expect(throws: LaunchError.self) { try Manifest(file: "m", text: volumeApp + bad) }
  }
}

/// `install NAME` reads the app from the volume and lists it; `start`
/// takes arguments, which come after the manifest's own; what the volume
/// doesn't permit is refused, each by its own error.
@Test func anInstalledAppStartsWithArguments() throws {
  let volume = FakeVolume()
  let l = try launcher()
  defer { l.stop() }
  try l.start([("a.m", "service a\nprogram tree\nexport\n")])
  var control = NodeIPC.NodeClient(channel: try l.controlChannel())
  func ctl(_ line: String) -> Bool { (try? control.write("ctl", offset: 0, Array((line + "\n").utf8))) != nil }
  // No volume: nothing to install from.
  #expect(!ctl("install va"))
  l.volume = volume.source
  // Not on the volume; names that leave the apps' directory.
  #expect(!ctl("install va"))
  #expect(!ctl("install .."))
  #expect(!ctl("install ../x"))
  #expect(!ctl("install a/b"))
  volume.lock.withLock {
    volume.manifests = [("va", volumeApp + "arg --fixed\n"), ("a", "service a\nprogram tree\napp A\n"),
                        ("vb", "service vb\nprogram tree\napp B\nresource mmio\n"),
                        ("vc", "service vc\nprogram tree\napp C\nuse va\n")]
  }
  // Its program isn't marked to run: refused, until it is.
  #expect(!ctl("install va"))
  #expect(l.apps == "")
  volume.lock.withLock { volume.runnable = ["va/tree"] }
  #expect(ctl("install va"))
  #expect(l.apps == "va\tVolume App\tstopped\tapp\n")
  #expect(waitFor(l, "va stopped restarts 0 volume"))
  // bootfs's service, hardware, an app: none of which a volume may be.
  #expect(!ctl("install a"))
  #expect(!ctl("install vb"))
  #expect(!ctl("install vc"))
  #expect(l.apps == "va\tVolume App\tstopped\tapp\n")
  // A program no longer marked: started, it fails and says so.
  volume.lock.withLock { volume.runnable = [] }
  #expect(ctl("start va one two"))
  #expect(waitFor(l, "va failed restarts 0 volume"))
  volume.lock.withLock { volume.runnable = ["va/tree"] }
  #expect(ctl("start va one two"))
  #expect(waitFor(l, "va running restarts 0 volume"))
  #expect(try read(l, "va", "status").contains("va --fixed one two"))
  #expect(l.apps == "va\tVolume App\trunning\tapp\n")
  // Running: the same start does nothing, installing again is refused, and
  // so is taking it out.
  #expect(ctl("start va other"))
  #expect(!ctl("install va"))
  #expect(!ctl("remove va"))
  #expect(try read(l, "va", "status").contains("va --fixed one two"))
  // A restart gives it the arguments it had.
  try l.restart("va")
  #expect(waitFor(l, "va running restarts 1 volume"))
  #expect(try read(l, "va", "status").contains("va --fixed one two"))
  // Stopped: installed again from what the volume holds now, started
  // without arguments, and taken out.
  try l.end("va")
  #expect(waitForPrefix(l, "va exited"))
  volume.lock.withLock { volume.manifests[0].1 = volumeApp + "arg --second\n" }
  #expect(ctl("install va"))
  #expect(ctl("start va"))
  #expect(waitFor(l, "va running restarts 2 volume"))
  #expect(try read(l, "va", "status").contains("va --second\n"))
  try l.end("va")
  #expect(waitForPrefix(l, "va exited"))
  // An icon: its path in the volume, listed once it runs again.
  volume.lock.withLock { volume.manifests[0].1 = volumeApp + "icon mine.icon\n" }
  #expect(ctl("install va"))
  #expect(l.apps == "va\tVolume App\tstopped\tapp\t\t/data/apps/va/mine.icon\n")
  #expect(ctl("start va"))
  #expect(waitFor(l, "va running restarts 3 volume"))
  #expect(l.apps == "va\tVolume App\trunning\tapp\t\t/data/apps/va/mine.icon\n")
  try l.end("va")
  #expect(waitForPrefix(l, "va exited"))
  #expect(!ctl("start nothing"))
  #expect(!ctl("remove nothing"))
  #expect(ctl("remove va"))
  #expect(l.apps == "")
  #expect(!ctl("start va"))
  #expect(!l.status.contains("va "))
}

/// A start asked for on seeing the app `failed` is queued, not ignored as
/// the failed one still in progress: the log line of the failure is written
/// after the state is `failed`, so it is asked there, on the supervisor's
/// own thread, where nothing else can have moved.
@Test func aStartAfterAFailedStartIsNotIgnored() throws {
  let volume = FakeVolume()
  let l = try launcher()
  defer { l.stop() }
  volume.lock.withLock {
    volume.manifests = [("va", volumeApp)]
    volume.runnable = ["va/tree"]
  }
  try l.start([("a.m", "service a\nprogram tree\nexport\n")])
  l.volume = volume.source
  var control = NodeIPC.NodeClient(channel: try l.controlChannel())
  func ctl(_ line: String) -> Bool { (try? control.write("ctl", offset: 0, Array((line + "\n").utf8))) != nil }
  #expect(ctl("install va"))
  volume.lock.withLock { volume.runnable = [] }
  let asked = Lock()
  nonisolated(unsafe) var done = false
  l.log = { line in
    guard line.hasPrefix("va didn't start") else { return }
    let again = asked.withLock { () -> Bool in defer { done = true }; return !done }
    guard again else { return }
    volume.lock.withLock { volume.runnable = ["va/tree"] }
    try? l.start("va")
  }
  #expect(ctl("start va"))
  #expect(waitFor(l, "va running restarts 0 volume"))
}
