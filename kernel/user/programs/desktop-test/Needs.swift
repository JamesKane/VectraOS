// What a machine may lack: someone at its keys and pointer (QEMU, which the harness drives by the `qemu:` lines), and a volume that keeps
// what is written. A check that needs one that isn't there is skipped, and the last line counts it: a board runs every other.
import Node
import Sys

nonisolated(unsafe) var hasInput = true
nonisolated(unsafe) var hasVolume = true
nonisolated(unsafe) var skipped = 0

/// A check that needs keys or the pointer. Its condition isn't asked without them.
func checkInput(_ condition: @autoclosure () -> Bool, _ name: StaticString) {
  if hasInput { check(condition(), name) } else { skipped += 1 }
}

/// A check that needs the volume.
func checkVolume(_ condition: @autoclosure () -> Bool, _ name: StaticString) {
  if hasVolume { check(condition(), name) } else { skipped += 1 }
}

/// `n` checks not made, for what `Needs` says is missing. (With everything there, the last line's total is this many more made.)
func skip(_ n: Int) { skipped += n }

/// Finds what is there: a listing of /data, and a key pressed by whoever reads the `qemu:` lines. A machine with no input device is not
/// asked for one. It comes before any window of the test's, so that no check hears the key.
func findNeeds(_ ns: Namespace) {
  hasVolume = (try? ns.list("/data")) != nil
  hasInput = false
  let drivers = ns.readText("/mnt/devmgr/status") ?? ""
  if holds(drivers, "virtio-input") || holds(drivers, "xhci") || holds(drivers, "ehci") {
    let before = statusNumbers(ns, "keys").first ?? 0
    print("qemu: sendkey shift")
    let deadline = Clock.monotonic() + 20_000_000_000
    while !hasInput, Clock.monotonic() < deadline {
      hasInput = (statusNumbers(ns, "keys").first ?? 0) > before
      if !hasInput { sleep(until: Clock.monotonic() + 50_000_000) }
    }
  }
}

/// The last line: every check passed, or how many failed, and what was skipped and why.
func summary() -> String {
  let total = checks + skipped
  var line = "athanor: desktop-test: \(checks - failures) of \(total) checks passed"
  if failures > 0 { line += ", \(failures) FAILED" }
  if skipped > 0 {
    line += ", \(skipped) skipped:"
    if !hasInput { line += " no keys or pointer" }
    if !hasVolume { line += hasInput ? " no volume" : ", no volume" }
  }
  return line + "\n"
}
