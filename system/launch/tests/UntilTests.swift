// SPDX-License-Identifier: BSD-3-Clause

// What Athanor's launcher added to the manifest and the policy: the hardware
// directives' forms, the older spelling, `until`, and a launch that outlives
// a service which ends before it answers.

import Dispatch
import IPC
@testable import Launch
import Node
import Testing

@Test func theScheduleDirectivesAreRead() throws {
  let m = try Manifest(file: "d.m", text: """
    service d
    program tree
    priority 8
    stack 128
    until
    """)
  #expect(m.priority == 8 && m.stackPages == 128 && m.untilLine == 5)
  #expect(!m.mintsCode)
  let plain = try Manifest(file: "p.m", text: "service p\nprogram tree\nprograms\n")
  #expect(plain.stackPages == 4 && plain.priority == nil && plain.untilLine == 0 && plain.mintsCode)
}

@Test(arguments: [
  ("device 1af4:1042\n", "x.m:3: unknown directive 'device'"),
  ("framebuffer\n", "x.m:3: unknown directive 'framebuffer'"),
  ("priority 256\n", "x.m:3: 'priority' is 0 to 255"),
  ("priority high\n", "x.m:3: 'priority' is 0 to 255"),
  ("stack 3\n", "x.m:3: 'stack' is 4 to 1024 pages"),
  ("stack 1025\n", "x.m:3: 'stack' is 4 to 1024 pages"),
  ("until\napp X\n", "x.m:3: 'until' and 'app': an app isn't started by the launch"),
  ("restart always\nuntil\n", "x.m:4: 'until' and 'restart': its end is the launch's"),
  ("log\n", "x.m:3: unknown directive 'log'"),
  ("authority 3\n", "x.m:3: unknown directive 'authority'"),
])
func aBadScheduleDirectiveSaysWhere(_ text: String, _ said: String) {
  #expect(throws: LaunchError(said)) { try Manifest(file: "x.m", text: "service x\nprogram tree\n" + text) }
}

/// None of it is a volume app's to ask.
@Test(arguments: ["resource mmio", "priority 200"])
func anAppOnTheVolumeGetsNoHardware(_ line: String) throws {
  let m = try Manifest(file: "apps/a/manifest", text: "service a\nprogram tree\napp A\n\(line)\n")
  let what = line.split(separator: " ")[0]
  #expect(m.volumeProblem(app: "a").map { "\($0)" } == "apps/a/manifest:4: '\(what)' isn't allowed in an app on the volume")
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
  // Its end is seen first, or its closed export: the log says whichever it was.
  let said = ["a ended before it answered", "a a.m:1: service 'a' didn't answer on its export"]
  #expect(eventually { lines.withLock { $0.contains { said.contains($0) } } }, "\(lines.withLock { $0 })")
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

/// A service that answers with its `store` locked: `ctl`'s `unlock` serves it, and `exit 0` ends the service.
let lockedStore = ProgramEntry { start in
  do throws(Status) {
    let dispatcher = try IPCDispatcher()
    let store = NodeTree(dispatcher: dispatcher)
    store.text("word", read: { "open\n" })
    let ends = try Channel.create()
    let raw = ends.b.release()
    let unlocked = Locked(false)
    let tree = NodeTree(dispatcher: dispatcher)
    tree.text("status", read: { unlocked.withLock { $0 } ? "store ready\n" : "store locked\n" })
    tree.text("ctl", read: { "" }, write: { (line: String) throws(NodeError) in
      if line.hasPrefix("exit") { Process.exit(code: 0) }
      guard line.hasPrefix("unlock") else { throw .invalid }
      unlocked.withLock { $0 = true }
      try? store.serve(Handle(raw: raw))
    })
    tree.mount("store", ends.a, removeWhenGone: false)
    guard let export = start.export() else { Process.exit(code: 96) }
    try tree.serve(export)
    try dispatcher.run()
  } catch { Process.exit(code: 97) }
  Process.exit(code: 95)
}

/// Reads its /store/word, which waits while the store is locked; 0 if it reads as it should.
let storeReader = ProgramEntry { start in
  guard let ns = try? Namespace(start) else { Process.exit(code: 98) }
  Process.exit(code: ns.readText("/store/word") == "open\n" ? 0 : 1)
}

/// A mount of a part of a service that is locked holds up neither the launch nor its own service's start: it
/// waits at its first use, and is served once the part is.
@Test func aLockedMountWaitsAtItsFirstUse() throws {
  let l = try Launcher(programs: programs + [("store", lockedStore), ("reader", storeReader)], rootJob: try Job.root())
  defer { l.stop() }
  let opened = Locked(false)
  try l.start([("s.m", "service s\nprogram store\nexport\n"), ("r.m", "service r\nprogram reader\nmount /store s/store\n"),
               ("b.m", "service b\nprogram tree\nexport\n")])
  l.whenOpen("s", "store") { opened.withLock { $0 = true } }
  #expect(l.state(of: "b") == "running")
  #expect(l.state(of: "r") == "running")
  #expect(!opened.withLock { $0 })
  var s = try l.open("s")
  try s.write("ctl", offset: 0, Array("unlock\n".utf8))
  #expect(waitFor(l, "r exited 0 restarts 0"))
  #expect(eventually { opened.withLock { $0 } })
  // From here on the mount goes straight to the store.
  try l.restart("r")
  #expect(waitFor(l, "r exited 0 restarts 1"))
}

/// A service that waits for a locked part before it answers holds up what uses it, and no other: those after it in the order start.
@Test func aServiceThatWaitsHoldsUpOnlyItsUsers() throws {
  let l = try Launcher(programs: programs + [("store", lockedStore), ("waits", waitsForStore), ("readsw", readsW)], rootJob: try Job.root())
  defer { l.stop() }
  let failed = Locked<String?>("not over")
  let lines = Locked<[String]>([])
  l.log = { line in lines.withLock { $0.append(line) } }
  let launch = try Thread.spawn {
    do throws(LaunchError) {
      try l.start([("s.m", "service s\nprogram store\nexport\n"), ("w.m", "service w\nprogram waits\nexport\nmount /store s/store\n"),
                   ("u.m", "service u\nprogram tree\nexport\nuse w\n"),
                   ("p.m", "service p\nprogram readsw\nmount /w w\nmount /u u\n"), ("b.m", "service b\nprogram tree\nexport\n")])
      failed.withLock { $0 = nil }
    } catch { failed.withLock { $0 = error.description } }
  }
  #expect(eventually { l.state(of: "b") == "running" }, "\(l.status)")
  // p mounts them, so it runs, and waits at its first use; u, which uses w at /svc, is yet to start.
  #expect(l.state(of: "w") == "starting" && l.state(of: "p") == "running" && l.state(of: "u") == nil, "\(l.status)")
  // The log says once why u isn't started, and what w is starting for.
  let why = "u isn't started yet: it waits for w, which waits for s's store, which is locked"
  #expect(eventually { lines.withLock { $0.filter { $0 == why }.count == 1 } }, "\(lines.withLock { $0 })")
  #expect(l.whyHeld("w") == "s's store, which is locked" && l.whyHeld("b") == nil)
  var s = try l.open("s")
  try s.write("ctl", offset: 0, Array("unlock\n".utf8))
  #expect(eventually { l.state(of: "u") == "running" }, "\(l.status)")
  try Thread.join(launch)
  #expect(waitFor(l, "p exited 0 restarts 0"), "\(l.status)")
  #expect(failed.withLock { $0 } == nil)
}

/// A service that answers once it has read its /store/word.
let waitsForStore = ProgramEntry { start in
  guard let ns = try? Namespace(start), ns.readText("/store/word") == "open\n", let export = start.export() else { Process.exit(code: 98) }
  do throws(Status) {
    let dispatcher = try IPCDispatcher()
    let tree = NodeTree(dispatcher: dispatcher)
    tree.text("word", read: { "w\n" })
    try tree.serve(export)
    try dispatcher.run()
  } catch { Process.exit(code: 97) }
  Process.exit(code: 95)
}

/// 0 once it has read what the service that waited serves, and what its user does.
let readsW = ProgramEntry { start in
  guard let ns = try? Namespace(start) else { Process.exit(code: 98) }
  Process.exit(code: ns.readText("/w/word") == "w\n" && (ns.readText("/u/svc") ?? "").hasPrefix("w") ? 0 : 1)
}
