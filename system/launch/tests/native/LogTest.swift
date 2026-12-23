// SPDX-License-Identifier: BSD-3-Clause

// bin/log-test: the launcher gives a program the level `croi.log=` names for
// it. It writes a line at each severity and one with print, reads the kernel's
// log ring (its manifest's `debuglog`) and checks that each line is there
// exactly when its severity reaches the level the program runs at, with the
// mark of its severity. Then it says which level that is, as a WARNING, so
// the line shows at every level the boots give it: `<service>: passed at
// warning`. Two services run it (levels and levels-warn), so that one command
// line shows a default level and a component's.

import Ring
import Sys

/// The kernel's log ring (services/console).
let slotSize = 64, slots = 512
let format: UInt64 = 0x4c4f_4701

@main struct LogTest {
  static func main() {
    let start = Startup.current
    run(start, start.args.first ?? "log-test")
  }

  /// Given its name: one read in the function that makes texts of it came out
  /// corrupt on arm64 (a short String's last byte).
  @inline(never) static func run(_ start: Startup, _ name: String) {
    guard let log = start.take(HandleType.log) else { Process.fail("no log (its manifest's `debuglog`)") }
    let size = RingLayout.size(slotSize: slotSize, count: slots)!
    guard let mapping = try? Mapping(log, length: UInt64(size), writable: false),
      var ring = unsafe NativeRing(attaching: mapping.address, size: size, producer: false, slotSize: slotSize,
                                   format: format, flags: RingLayout.overwrite)
    else { Process.fail("the log isn't a ring of its kind") }

    Log.trace("\(name): trace line")
    Log.debug("\(name): debug line")
    print("\(name): print line")
    Log.info("\(name): info line")
    Log.warning("\(name): warning line")
    Log.error("\(name): error line")

    // Each line as the console has it, and whether the ring does.
    let lines = ["\(name): trace line", "\(name): debug line", "\(name): print line", "\(name): info line",
                 "W> \(name): warning line", "E> \(name): error line"]
    let severities = [Log.Severity.trace, Log.Severity.debug, Log.Severity.info, Log.Severity.info, Log.Severity.warning, Log.Severity.error]
    var seen = [Bool](repeating: false, count: 6)
    var slot = [UInt8](repeating: 0, count: slotSize)
    var dropped: UInt64 = 0
    while unsafe slot.withUnsafeMutableBytes({ unsafe ring.read(to: $0.baseAddress!, dropped: &dropped) }) {
      let length = min(Int(slot[18]) | Int(slot[19]) << 8, slotSize - 24)
      for n in 0..<6 where holds(slot, length, lines[n]) { seen[n] = true }
    }
    var right = true
    for n in 0..<6 where seen[n] != (severities[n] >= Log.level) { right = false }
    guard right else {
      Log.error("\(name): FAILED at level \(Log.level)")
      for n in 0..<6 { Log.error("\(name):   line \(n) \(seen[n] ? "was" : "wasn't") written") }
      Process.exit(code: 1)
    }
    let level = ["trace", "debug", "info", "warning", "error"][Int(Log.level >> 4) - 1]
    Log.warning("\(name): passed at \(level)")
    withExtendedLifetime(mapping) {}
    Process.exit(code: 0)
  }

  /// Whether the record in `slot`, of `length` bytes, is `line` and its newline.
  static func holds(_ slot: [UInt8], _ length: Int, _ line: String) -> Bool {
    let want = Array(line.utf8)
    guard length == want.count + 1, slot[24 + want.count] == 0x0a else { return false }
    for i in 0..<want.count where slot[24 + i] != want[i] { return false }
    return true
  }
}
