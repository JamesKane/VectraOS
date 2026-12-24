// SPDX-License-Identifier: BSD-3-Clause

// The launcher (launcher(8)): the program userboot starts. It reads the boot
// image's manifests, launches every service as Launch does, keeps the crash
// records on the volume once fs has mounted it, installs the volume's apps
// (Volume.swift), starts programs pushed to it (Push.swift), and ends when
// every service marked `until` has, with the first nonzero code of theirs;
// with none marked it runs for as long as the machine does.

import DevMgrPCI
import Launch
import Node
import Sys

func run(_ started: Startup) throws(Status) -> UInt64 {
  guard let image = started.take(HandleType.bootfs) else { return 0xe001 }
  // The root lease, to give away, and first what this program keeps of it:
  // the Traps that restart the machine and sample it.
  var root: RootBroker? = nil
  var traps: Traps? = nil
  if let lease = RootLease.taken(started) {
    traps = Traps(root: lease.handle.raw)
    root = RootBroker(lease)
  }
  let launcher = try Launcher(image: image, log: started.take(HandleType.log), devices: root, traps: traps)
  launcher.tolerant = true
  launcher.log = { say($0) }
  // The levels the kernel's command line asks for (croi.log=): each program's goes in its LOG, the launcher's own is taken here.
  launcher.logSpecs = LogSpec.specs(in: started.environment)
  // And the words for one service (`NAME.WORD=VALUE`).
  launcher.bootWords = started.environment
  if let own = LogSpec.level(in: launcher.logSpecs, for: "launcher"), let severity = LogSpec.severity(of: own) { Log.start(at: severity) }
  // A cpu image's: programs pushed to the volume run before the boot image's.
  let push = launcher.file("etc/launcher/push").map { Push($0, launcher: launcher) }
  if let push { launcher.pushed = { name in push.program(name) } }
  // An image for a volume that is someone else's to change says that nothing is to be written there: this boot isn't counted, its crash records stay here.
  let records = launcher.file("etc/launcher/no-records") == nil
  launcher.readied = { name in
    guard launcher.exports(name) else { return }
    say("\(name) answers")
    // Before what mounts /data starts, unless the volume is locked.
    if records, NodeIPC.same(name, "fs") { launcher.whenOpen(name, "volume") { launcher.keepCrashes(on: name, at: "volume") } }
    if let push, NodeIPC.same(name, push.service) { launcher.whenOpen(name, "volume") { push.made() } }
  }
  // Apps installed on the volume, in an image that says where they are.
  let volume = launcher.file("etc/launcher/apps").map { Volume($0, launcher: launcher) }
  launcher.volume = volume?.source
  let manifests = launcher.manifests()
  say("starting \(manifests.count) services")
  do throws(LaunchError) { try launcher.start(manifests) } catch {
    say(error.description)
    launcher.stop()
    return 0xe010
  }
  volume?.scan()
  root?.close()
  say(launcher.hardware)
  if let shared = launcher.shared { say(shared) }
  guard launcher.marksUntil else {
    // Its other threads supervise; reboot(8) and poweroff(8) end the machine.
    // (A word nothing wakes, not a Signal: a wait on one that no one else can raise is answered at once.)
    let word = unsafe UnsafeMutablePointer<UInt32>.allocate(capacity: 1)
    unsafe word.initialize(to: 0)
    while true { unsafe try? Futex.wait(word, current: 0) }
  }
  let result = launcher.waitForUntil()
  launcher.letCommandsEnd()
  launcher.stop()
  say("the launch ended with \(result)")
  return UInt64(bitPattern: result)
}

func say(_ text: String) { Log.info("athanor: launcher: " + text) }

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  var code: UInt64 = 0
  do throws(Status) { code = try run(try Startup.run(at: startup)) } catch { code = 0xe000 | UInt64(error.rawValue) }
  Process.exit(code: code)
}
