// SPDX-License-Identifier: BSD-3-Clause

// What Athanor's launcher added to the manifest and the policy: the hardware
// directives' forms, the older spelling, `until`, and a launch that outlives
// a service which ends before it answers.

import Dispatch
import IPC
@testable import Launch
import Node
import Testing

@Test func theHardwareDirectivesAreRead() throws {
  let m = try Manifest(file: "d.m", text: """
    service d
    program tree
    device 1af4:1042 class=010802
    device 1af4:1001
    framebuffer
    priority 8
    stack 128
    until
    """)
  #expect(m.devices.map { $0.match } == ["1af4:1042", "class=010802", "1af4:1001"])
  #expect(m.devices.map { $0.line } == [3, 3, 4])
  #expect(m.framebufferLine == 5 && m.priority == 8 && m.stackPages == 128 && m.untilLine == 8)
  #expect(!m.mintsCode)
  let plain = try Manifest(file: "p.m", text: "service p\nprogram tree\nprograms\n")
  #expect(plain.stackPages == 4 && plain.priority == nil && plain.untilLine == 0 && plain.mintsCode)
}

@Test(arguments: [
  ("device\n", "x.m:3: 'device' takes VVVV:DDDD or class=CCSSPP"),
  ("priority 256\n", "x.m:3: 'priority' is 0 to 255"),
  ("priority high\n", "x.m:3: 'priority' is 0 to 255"),
  ("stack 3\n", "x.m:3: 'stack' is 4 to 1024 pages"),
  ("stack 1025\n", "x.m:3: 'stack' is 4 to 1024 pages"),
  ("until\napp X\n", "x.m:3: 'until' and 'app': an app isn't started by the launch"),
  ("restart always\nuntil\n", "x.m:4: 'until' and 'restart': its end is the launch's"),
  ("log\n", "x.m:3: unknown directive 'log'"),
  ("authority 3\n", "x.m:3: unknown directive 'authority'"),
])
func aBadHardwareDirectiveSaysWhere(_ text: String, _ said: String) {
  #expect(throws: LaunchError(said)) { try Manifest(file: "x.m", text: "service x\nprogram tree\n" + text) }
}

/// The files of `athanor/manifests/`: `log`, `authority`, an `arg` line that
/// is one argument, and `mount PATH launcher`.
@Test func theOlderSpellingIsReadInItsOwnDirectory() throws {
  #expect(Manifest.isOld("athanor/manifests/a") && !Manifest.isOld("etc/manifests/a.manifest"))
  let text = "service a\nprogram athanor/rc\narg -c\narg echo two words\nauthority 3\nlog\nmount /svc/launcher launcher\n"
  let m = try Manifest(file: "athanor/manifests/a", text: text, old: true)
  #expect(m.args == ["-c", "echo two words"])
  #expect(m.mintsCode && m.debuglogLine == 6 && m.launcherLine == 7 && m.machineLine == 7 && m.grants.isEmpty)
  #expect(try Manifest(file: "a.m", text: "service a\nprogram tree\narg echo two words\n").args == ["echo", "two", "words"])
}

/// None of it is a volume app's to ask.
@Test(arguments: ["device 1af4:1042", "framebuffer", "priority 200"])
func anAppOnTheVolumeGetsNoHardware(_ line: String) throws {
  let m = try Manifest(file: "apps/a/manifest", text: "service a\nprogram tree\napp A\n\(line)\n")
  let what = line.split(separator: " ")[0]
  #expect(m.volumeProblem(app: "a").map { "\($0)" } == "apps/a/manifest:4: '\(what)' isn't allowed in an app on the volume")
}

@Test func aLauncherWithNoDevicesRefusesThem() {
  #expect(launchError([("d.m", "service d\nprogram tree\ndevice 1af4:1042\n")]) == "d.m:3: no devices to grant")
  #expect(launchError([("d.m", "service d\nprogram tree\nframebuffer\n")]) == "d.m:3: no framebuffer to grant")
}

/// The launch ends once every `until` service has: with the first nonzero
/// code of theirs, and none of them started again.
@Test func theLaunchEndsWithItsUntilServices() throws {
  let l = try launcher()
  defer { l.stop() }
  try l.start([
    ("a.m", "service a\nprogram tree\nexport\nuntil\n"),
    ("b.m", "service b\nprogram tree\nexport\nuntil\n"),
    ("c.m", "service c\nprogram tree\nexport\n"),
  ])
  let result = Locked<Int64?>(nil)
  let waiter = try Thread.spawn { result.withLock { $0 = l.waitForUntil() } }
  defer { try? Thread.join(waiter) }
  var a = try l.open("a")
  var actl = try a.open("ctl")
  _ = try? actl.writeText("exit 7")
  #expect(waitFor(l, "a exited 7 restarts 0"))
  #expect(l.untilLeft == 1)
  var b = try l.open("b")
  var bctl = try b.open("ctl")
  _ = try? bctl.writeText("exit 9")
  #expect(eventually { result.withLock { $0 } != nil })
  #expect(result.withLock { $0 } == 7)
  #expect(waitFor(l, "c running restarts 0"))
}

/// Closes its export and ends: a driver whose device isn't there.
let absent = ProgramEntry { _ in Process.exit(code: 3) }

/// A tolerant launch goes on past a service that ends before it answers;
/// one that isn't fails with it.
@Test func aTolerantLaunchOutlivesAServiceThatEndsEarly() throws {
  let files = [("a.m", "service a\nprogram absent\nexport\n"), ("b.m", "service b\nprogram tree\nexport\n")]
  let strict = try Launcher(programs: programs + [("absent", absent)], rootJob: try Job.root())
  defer { strict.stop() }
  #expect(throws: LaunchError.self) { try strict.start(files) }
  let l = try Launcher(programs: programs + [("absent", absent)], rootJob: try Job.root())
  defer { l.stop() }
  l.tolerant = true
  let lines = Locked<[String]>([])
  l.log = { line in lines.withLock { $0.append(line) } }
  try l.start(files)
  #expect(waitFor(l, "a exited 3 restarts 0"))
  #expect(waitFor(l, "b running restarts 0"))
  #expect(eventually { lines.withLock { $0.contains("a ended before it answered") } })
}

/// One whose policy restarts it is, up to the storm's limit.
@Test func aTolerantLaunchRestartsWhatEndedEarly() throws {
  let l = try Launcher(programs: programs + [("absent", absent)], rootJob: try Job.root())
  defer { l.stop() }
  l.tolerant = true
  let lines = Locked<[String]>([])
  l.log = { line in lines.withLock { $0.append(line) } }
  try l.start([("a.m", "service a\nprogram absent\nexport\nrestart on-failure\n")])
  #expect(eventually { lines.withLock { $0.contains("a left failed: exited 3, 5 restarts within 30 seconds") } }, "\(l.status)")
  #expect(l.status.hasPrefix("a failed (restarted 5 times in 30 s) restarts 5"), "\(l.status)")
}
