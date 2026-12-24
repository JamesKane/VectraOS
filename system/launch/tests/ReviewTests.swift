// SPDX-License-Identifier: BSD-3-Clause

// The launch review's checks (wave 5 of docs/review.md), hosted: each fails
// until its finding is fixed, and checks a mechanism, not a time.

import Dispatch
import IPC
@testable import Launch
import Node
import Testing

/// Whether `condition` holds before a bound that only catches a hang.
func eventually(_ condition: () -> Bool) -> Bool {
  let end = Clock.monotonic() + 60_000_000_000
  while Clock.monotonic() < end {
    if condition() { return true }
    sleep(until: Clock.monotonic() + 5_000_000)
  }
  return condition()
}

/// An app on the volume may use and mount only the services its install
/// record grants, none unless it says so; `use env` is the launcher's own.
@Test func anAppOnTheVolumeUsesOnlyWhatItsInstallRecordGrants() throws {
  let text = "service a\nprogram tree\nexport\napp A\nuse env\nuse fs\nmount /p net/x\n"
  let m = try Manifest(file: "apps/a/manifest", text: text)
  #expect(m.volumeProblem(app: "a").map { "\($0)" } == "apps/a/manifest:6: service 'fs' isn't granted to this app (its install record)")
  #expect(m.volumeProblem(app: "a", granted: ["fs"]).map { "\($0)" }
    == "apps/a/manifest:7: service 'net' isn't granted to this app (its install record)")
  #expect(m.volumeProblem(app: "a", granted: ["fs", "net"]) == nil)
}

/// An app whose install record grants nothing is refused what it uses, by `install`.
@Test func installRefusesAnAppThatUsesWhatItWasNotGranted() throws {
  let volume = FakeVolume()
  let l = try launcher()
  defer { l.stop() }
  try l.start([("a.m", "service a\nprogram tree\nexport\n")])
  l.volume = volume.source
  volume.lock.withLock {
    volume.manifests = [("va", volumeApp + "use a\n")]
    volume.runnable = ["va/tree"]
  }
  #expect(throws: LaunchError.self) { try l.install("va") }
  volume.lock.withLock { volume.granted = ["a"] }
  try l.install("va")
}

/// A service that holds its export and never answers on it.
let mute = ProgramEntry { start in
  let export = start.export()
  withExtendedLifetime(export) {
    while true { sleep(until: Clock.monotonic() + 10_000_000) }
  }
}

/// There is no time limit on a service's answer: one that stays silent is
/// `starting`, and holds up only what uses it, not the services beside it.
@Test func aSilentServiceHoldsUpOnlyWhatUsesIt() throws {
  let l = try Launcher(programs: programs + [("mute", mute)], rootJob: try Job.root())
  let outcome = Lock()
  nonisolated(unsafe) var thrown: LaunchError?
  nonisolated(unsafe) var returned = false
  let thread = try Thread.spawn {
    do throws(LaunchError) {
      try l.start([
        ("mute.m", "service mute\nprogram mute\nexport\nearly\n"),
        ("b.m", "service b\nprogram tree\nexport\n"),
        ("c.m", "service c\nprogram tree\nexport\nuse mute\n"),
      ])
    } catch {
      outcome.withLock { thrown = error }
    }
    outcome.withLock { returned = true }
  }
  #expect(waitFor(l, "b running restarts 0"))
  #expect(l.status.contains("mute starting restarts 0"), "\(l.status)")
  #expect(!l.status.contains("c "), "\(l.status)")
  #expect(!outcome.withLock { returned })
  // The end of the mute service is the end of the wait.
  try l.kill("mute")
  #expect(eventually { outcome.withLock { returned } })
  #expect(outcome.withLock { thrown } != nil)
  _ = try? thread.wait(for: Signals.terminated)
  l.stop()
}

/// A service that closes its export without answering, and stays a live process.
let silent = ProgramEntry { start in
  _ = start.export()
  while true { sleep(until: Clock.monotonic() + 10_000_000) }
}

/// An app on the volume may not say `machine`: it is the right to restart
/// and power off the machine (manifest(6)), which the volume's apps, like
/// `launcher`'s tree, never hold.
@Test func anAppOnTheVolumeMayNotAskForTheMachine() throws {
  let m = try Manifest(file: "apps/a/manifest", text: "service a\nprogram tree\nexport\napp A\nmachine\n")
  #expect(m.volumeProblem(app: "a").map { "\($0)" } == "apps/a/manifest:5: 'machine' isn't allowed in an app on the volume")
}

/// A service that closes its export and answers nothing is `failed`: nothing
/// is left of it running, which `apps` (a service with an icon is listed) says
/// by not calling it `running`. Left alive, the supervisor's retry would start
/// a second instance beside it.
@Test func aServiceThatDidNotAnswerIsNotLeftRunning() throws {
  let l = try Launcher(programs: programs + [("silent", silent)], rootJob: try Job.root())
  defer { l.stop() }
  #expect(throws: LaunchError.self) {
    try l.start([("s.m", "service s\nprogram silent\nexport\nicon s.icon\n")])
  }
  #expect(eventually { !l.apps.contains("\trunning\t") }, "\(l.apps)")
}

/// An app taken out of `apps` is not startable by `restart` either.
@Test func aRemovedAppCannotBeRestarted() throws {
  let volume = FakeVolume()
  let l = try launcher()
  defer { l.stop() }
  volume.lock.withLock {
    volume.manifests = [("va", volumeApp)]
    volume.runnable = ["va/tree"]
  }
  try l.start([("a.m", "service a\nprogram tree\nexport\n")])
  l.volume = volume.source
  try l.install("va")
  try l.remove(app: "va")
  #expect(throws: LaunchError.self) { try l.restart("va") }
  #expect(l.apps == "")
}

/// An app installed again with other mounts reconnects through the
/// forwarders of its new manifest, not of the one it replaced: node "0" of
/// its forwarders was its first manifest's first mount.
@Test func aReinstalledAppReconnectsItsNewMounts() throws {
  let volume = FakeVolume()
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nrestart always\narg A\n"),
    ("b.m", "service b\nprogram tree\nexport\nrestart always\narg B\n"),
  ])
  l.volume = volume.source
  let app = "service va\nprogram tree\nexport\napp V\narg /p/status\n"
  volume.lock.withLock {
    volume.manifests = [("va", app + "mount /p a\n")]
    volume.runnable = ["va/tree"]
    volume.granted = ["a", "b"]
  }
  try l.install("va")
  try l.start("va")
  #expect(waitFor(l, "va running restarts 0 volume"))
  #expect(try read(l, "va", "peer") == "a A\n")
  try l.end("va")
  #expect(waitForPrefix(l, "va exited"))
  volume.lock.withLock { volume.manifests = [("va", app + "mount /p b\n")] }
  try l.install("va")
  try l.start("va")
  #expect(waitFor(l, "va running restarts 1 volume"))
  #expect(try read(l, "va", "peer") == "b B\n")
  // b restarts: /p reconnects to the new b, as its manifest says.
  var held = try l.open("b")
  var ctl = try held.open("ctl")
  _ = try? ctl.writeText("exit 3")
  #expect(waitFor(l, "b running restarts 1"))
  let again = try read(l, "va", "peer")
  #expect(again == "b B\n", "\(again)")
}

/// Installing an app again doesn't add its `/svc` to the users of the
/// services it `use`s once more: the old tree is gone with the old manifest.
@Test func aReinstalledAppIsOneUserOfItsService() throws {
  let volume = FakeVolume()
  let l = try launcher()
  defer { l.stop() }
  try l.start([("a.m", "service a\nprogram tree\nexport\n")])
  l.volume = volume.source
  volume.lock.withLock {
    volume.manifests = [("va", volumeApp + "use a\n")]
    volume.runnable = ["va/tree"]
    volume.granted = ["a"]
  }
  for round in 0..<3 {
    try l.install("va")
    try l.start("va")
    #expect(waitFor(l, "va running restarts \(round) volume"))
    try l.end("va")
    #expect(waitForPrefix(l, "va exited"))
  }
  #expect(l.service("a")?.usedBy.count == 1)
}

/// Every resource the launcher was given to grant is closed with it.
@Test func aLauncherClosesEveryResourceItWasGiven() throws {
  var raws: [(String, UInt32)] = []
  do {
    let l = try launcher()
    // The control: a resource `deinit` does close.
    func give(_ name: String, _ allow: (Launcher, consuming Handle) -> Void) throws {
      let h = try Counter.create()
      raws.append((name, h.raw))
      allow(l, h)
    }
    try give("tracing") { $0.allow(tracing: $1) }
    try give("info") { $0.allow(info: $1) }
    try give("profile") { $0.allow(profile: $1) }
    try give("gpuPriority") { $0.allow(gpuPriority: $1) }
    try give("cpuControl") { $0.allow(cpuControl: $1) }
    try give("power") { $0.allow(power: $1) }
    try give("iommu") { $0.allow(iommu: $1) }
    try give("msi") { $0.allow(msi: $1) }
    try give("reload") { $0.allow(reload: $1) }
    l.stop()
  }
  var open: [String] = []
  for (name, raw) in raws {
    let h = Handle(raw: raw)
    if (try? h.info()) != nil { open.append(name) }
    _ = h.release()  // a probe, not the owner
  }
  #expect(!open.contains("tracing"), "the launcher itself wasn't freed")
  #expect(open.isEmpty, "left open: \(open)")
}

/// A packet on a service's key is an end only if the instance it was bound to
/// has ended: `restart` of a stopped app and `start` of it, asked before the
/// supervisor runs, are two packets, and the second must not end the instance
/// the first started (its handle dropped while it runs, a second one started).
@Test func aStartAfterARestartOfAStoppedAppIsNotAnEnd() throws {
  let volume = FakeVolume()
  let l = try launcher()
  defer { l.stop() }
  volume.lock.withLock {
    volume.manifests = [("va", volumeApp)]
    volume.runnable = ["va/tree"]
  }
  try l.start([
    ("s1.m", "service s1\nprogram tree\nexport\n"),
    ("s2.m", "service s2\nprogram tree\nexport\n"),
  ])
  l.volume = volume.source
  try l.install("va")
  let seen = Lock()
  nonisolated(unsafe) var queued = false
  nonisolated(unsafe) var s2Ended = false
  l.log = { line in
    if line.hasPrefix("s1 exited") {
      // On the supervisor's thread: both packets are queued before it reads either.
      try? l.restart("va")
      try? l.start("va")
      seen.withLock { queued = true }
    } else if line.hasPrefix("s2 exited") {
      seen.withLock { s2Ended = true }
    }
  }
  try l.kill("s1")
  #expect(eventually { seen.withLock { queued } })
  // s2's packet follows both of va's, so its line says they have been read.
  try l.kill("s2")
  #expect(eventually { seen.withLock { s2Ended } })
  #expect(waitFor(l, "va running restarts 0 volume"), "\(l.status)")
  #expect(!l.status.contains("restarts 1"), "\(l.status)")
}

/// `end` while the service's restart is being made (its old instance's end
/// seen, the new one not yet a process): it must stay ended, as devmgr's
/// `power DEVICE off` and warm boot take it to be. `extraStartup` holds the
/// restart there.
@Test func endDuringARestartLeavesTheServiceDown() throws {
  let l = try launcher()
  let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
  let instances = Locked(0)
  l.extraStartup = { (_: String, _: Startup) in
    let n = instances.withLock { n in
      n += 1
      return n
    }
    if n == 2 {
      entered.signal()
      gate.wait()
    }
  }
  try l.start([("s.m", "service s\nprogram tree\nexport\nrestart on-failure\n")])
  try l.kill("s")
  entered.wait()
  let thread = try Thread.spawn {
    _ = try? l.end("s")
    ended.signal()
  }
  // Bounded: an `end` that waits for the restart returns only once it is let go.
  _ = ended.wait(timeout: .now() + 1)
  gate.signal()
  try Thread.join(thread)
  // Settled: whatever the restart started has been ended again.
  #expect(eventually { !l.status.hasPrefix("s starting") }, "\(l.status)")
  #expect(!waitsAsRunning(l), "\(l.status)")
}

/// Whether `s` is still running once it has had a hang guard's time to end.
private func waitsAsRunning(_ l: Launcher) -> Bool {
  let end = Clock.monotonic() + 3_000_000_000
  while Clock.monotonic() < end {
    if !l.status.hasPrefix("s running") { return false }
    sleep(until: Clock.monotonic() + 5_000_000)
  }
  return true
}

/// A call to a service that has answered waits `exportTimeout` for its reply,
/// those made through `open` too: devmgr reads `temperatures` and writes `ctl`
/// through them on its one dispatcher thread, and a silent driver must not
/// hold it for good.
@Test func aClientFromOpenDoesNotWaitForEver() throws {
  let l = try launcher()
  try l.start([("s.m", "service s\nprogram tree\nexport\n")])
  let client = try l.open("s")
  #expect(client.connection.timeout != nil)
}

/// `startUnawaited` returns without the service's answer, and says how it
/// went when there is one: a silent service holds up no one, and ending it is
/// its failure to answer.
@Test func aServiceStartedUnawaitedSaysWhenItAnswers() throws {
  let l = try Launcher(programs: programs + [("mute", mute)], rootJob: try Job.root())
  defer { l.stop() }
  let silent = Locked<LaunchError??>(nil), served = Locked<LaunchError??>(nil)
  try l.startUnawaited((path: "a.m", text: "service a\nprogram mute\nexport\n")) { e in
    silent.withLock { $0 = .some(e) }
  }
  try l.startUnawaited((path: "s.m", text: "service s\nprogram tree\nexport\n")) { e in
    served.withLock { $0 = .some(e) }
  }
  #expect(eventually { served.withLock { $0 != nil } })
  #expect(served.withLock { $0 } == .some(nil), "\(l.status)")
  // It hasn't answered: still starting, and nothing said of it.
  #expect(l.state(of: "a") == "starting")
  #expect(silent.withLock { $0 == nil })
  try l.end("a")
  #expect(eventually { silent.withLock { $0 != nil } })
  #expect(silent.withLock { ($0 ?? nil) != nil }, "\(l.status)")
}

/// A mount made through the launcher reaches each new instance; one made of a
/// channel alone goes with its instance.
@Test func aMountMadeByTheLauncherSurvivesARestart() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([("s.m", "service s\nprogram tree\nexport\nrestart on-failure\n")])
  let dispatcher = try IPCDispatcher()
  let tree = NodeTree(dispatcher: dispatcher)
  try l.mount("s", [], in: tree, at: "drivers/s")
  let ends = try Channel.create()
  try tree.serve(ends.a)
  let thread = try Thread.spawn { _ = try? dispatcher.run() }
  defer {
    dispatcher.stop()
    try? Thread.join(thread)
  }
  var client = NodeIPC.NodeClient(channel: ends.b)
  let before = try client.open("drivers/s")
  _ = consume before
  try l.kill("s")
  #expect(eventually { l.status.hasPrefix("s running restarts 1") }, "\(l.status)")
  // The forwarder was pointed at the new instance.
  #expect(eventually { (try? client.open("drivers/s")) != nil })
}

/// The service that holds the hardware isn't ended while the machine runs: a
/// command to end it is refused, and where it ends all the same, or the
/// launcher would have to end it before its devices are quiet, the machine
/// is reset, once and before anything else is done about it.
@Test func theEndOfTheOneThatHoldsTheHardwareResetsTheMachine() throws {
  let l = try launcher()
  var stopped = false
  defer { if !stopped { l.stop() } }
  l.allow(resource: .mmio, try Counter.create())
  try l.start([
    (path: "d.m", text: "service d\nprogram tree\nresource mmio\nexport\nshutdown nothing quiesce\n"),
    (path: "o.m", text: "service o\nprogram tree\nexport\nshutdown nothing sync\n"),
  ])
  let resets = { l.backing.resets.withLock { $0 } }
  var kinds: [LaunchError.Kind] = []
  do throws(LaunchError) { try l.kill("d") } catch { kinds.append(error.kind) }
  do throws(LaunchError) { try l.restart("d") } catch { kinds.append(error.kind) }
  #expect(kinds == [.denied, .denied])
  #expect(l.status.hasPrefix("d running restarts 0\n") && resets().isEmpty)
  // Any other may end, or not take its line, and the machine runs on.
  try l.kill("o")
  #expect(waitForPrefix(l, "o exited") && resets().isEmpty)
  l.stop()
  stopped = true
  #expect(resets() == ["d didn't take its shutdown line"])
}

/// Where the one that holds the hardware doesn't say that its devices are
/// quiet, a restart is refused, again when it is asked again, and a power-off goes on.
@Test func aRestartIsRefusedWhileADeviceMayRunOnAndAPowerOffIsNot() throws {
  let l = try launcher()
  defer { l.stop() }
  l.allow(resource: .mmio, try Counter.create())
  try l.start([(path: "devmgr.m", text: "service devmgr\nprogram tree\nresource mmio\nexport\nshutdown nothing quiesce\n")])
  for _ in 0..<2 {
    var said = ""
    do throws(LaunchError) { try l.powerDown("reboot") } catch { said = error.description }
    #expect(said == "devmgr hasn't quieted the devices: a GPU may run on in the next system's memory; turn the power off")
  }
  // The command itself was tried: the tree of this one has no such file.
  var said = ""
  do throws(LaunchError) { try l.powerDown("poweroff") } catch { said = error.description }
  #expect(said == "devmgr refused poweroff")
  #expect(l.backing.resets.withLock { $0.isEmpty })
}

/// A device that a reset stops holds up no restart: the file that the line was
/// refused by says so of each, and anything else counts as one that may run on.
@Test func aRestartGoesOnOverADeviceThatAResetStops() throws {
  for (says, refused) in [("disk reset", false), ("gpu power", true)] {
    let l = try launcher()
    defer { l.stop() }
    l.allow(resource: .mmio, try Counter.create())
    try l.start([(path: "devmgr.m", text: "service devmgr\nprogram unquiet\narg \(says)\nresource mmio\nexport\nshutdown ctl quiesce\n")])
    var said = ""
    do throws(LaunchError) { try l.powerDown("reboot") } catch { said = error.description }
    #expect(said == (refused ? "devmgr hasn't quieted the devices: a GPU may run on in the next system's memory; turn the power off" : "devmgr refused reboot"))
  }
  #expect(Launcher.Devices(.taken) == .quiet)
  #expect(Launcher.Devices(.not("a reset\nb reset\n")) == .resetStops)
  for says in ["", "a reset\nb power\n", " reset\n", "reset\n", "areset\n"] { #expect(Launcher.Devices(.not(says)) == .mayRunOn, "\(says)") }
}

@Test func theOneThatHoldsTheHardwareEndsByItself() throws {
  let l = try launcher()
  defer { l.stop() }
  l.allow(resource: .mmio, try Counter.create())
  try l.start([(path: "d.m", text: "service d\nprogram tree\nresource mmio\nexport\n")])
  var d = try l.open("d")
  var ctl = try d.open("ctl")
  try? ctl.writeText("exit 3")
  #expect(waitFor(l, "d exited 3 restarts 0"))
  #expect(l.backing.resets.withLock { $0 } == ["d ended"])
}
