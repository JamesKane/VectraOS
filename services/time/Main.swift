// SPDX-License-Identifier: BSD-3-Clause

// bin/time: the time service (time(4), D48). The machine's clock starts as
// firmware's, if it has one; this service sets it for every program at once
// (`Clock.setUTC`, by its manifest's `clock`): from a clock driver's date
// where devmgr has one, waited for 20 s, and to the date its `ctl` is
// written, which a driver's clock is set to as well. Its tree: `status`,
// what set the clock last; `ctl`, `set DATE`.

import IPC
import Node
import Sys

@main struct TimeService {
  static func main() {
    let start = Startup.current
    guard let trap = start.take(HandleType.info(HandleType.clock)) else {
      Process.fail("nothing to set the clock with (its manifest's `clock`)")
    }
    let clock = MachineClock(trap, try? Namespace(start))
    // On a thread of its own: the tree answers meanwhile, so whatever uses
    // this service doesn't wait for a driver.
    do throws(Status) { _ = try Thread.spawn { clock.awaitDriver(seconds: 20) }.release() } catch {
      Process.fail("can't start a thread: status \(error.rawValue)")
    }
    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { clock.status })
      tree.text("ctl", read: { "" }, write: { (text: String) throws(NodeError) in
        // `set 2026-11-01T18:04:05Z`
        let words = text.utf8.split(whereSeparator: { $0 == 0x20 || $0 == 0x0A })
        guard words.count == 2, words[0].elementsEqual("set".utf8), clock.set(String(decoding: words[1], as: UTF8.self)) else {
          throw .invalid
        }
      })
      guard let export = start.export() else { Process.fail("no export (its manifest's `export`)") }
      try tree.serve(export)
      dispatcher.run()
    } catch {
      Process.fail("can't serve: status \(error.rawValue)")
    }
  }
}

/// The clock every program reads, and the driver's that it is set from: a
/// file that reads and is written as `2026-11-01T18:04:05Z`.
final class MachineClock: @unchecked Sendable {
  static let driver = "/mnt/devmgr/dev/rtc0/rtc"
  let trap: Handle
  let ns: Namespace?
  /// Held to set the clock and to say what set it.
  let lock = Lock()
  var line: String
  /// Set, by a driver or by hand: a driver isn't waited for any more.
  var isSet = false

  init(_ trap: consuming Handle, _ ns: Namespace?) {
    self.trap = trap
    self.ns = ns
    line = Clock.hasRealtime ? MachineClock.said("found", Clock.realtime() / 1_000_000_000) : "no clock\n"
  }

  var status: String { lock.withLock { line } }

  static func said(_ how: String, _ seconds: Int64) -> String {
    "\(how) \(RTC.text(unixSeconds: seconds)) utc \(seconds * 1_000_000_000)\n"
  }

  /// The clock set from a driver's, which has `seconds` to appear.
  func awaitDriver(seconds: Int) {
    let deadline = Clock.monotonic() + Int64(seconds) * 1_000_000_000
    while Clock.monotonic() < deadline {
      let done = lock.withLock { isSet || setFromDriver() }
      if done { return }
      sleep(until: Clock.monotonic() + 250_000_000)
    }
  }

  /// The clock set to `date`, and a driver's first where there is one:
  /// false for a date that isn't one, or that the driver refuses.
  func set(_ date: String) -> Bool {
    guard let utc = RTC.unixNanoseconds(text: date) else { return false }
    return lock.withLock {
      guard let ns, (try? ns.open(MachineClock.driver)) != nil else { return step("set by hand", utc) }
      return ns.writeText(MachineClock.driver, date + "\n") && setFromDriver()
    }
  }

  private func setFromDriver() -> Bool {
    guard let text = ns?.readText(MachineClock.driver), let utc = RTC.unixNanoseconds(text: text) else { return false }
    return step("set from \(MachineClock.driver)", utc)
  }

  /// `utc`, a whole second, is now.
  private func step(_ how: String, _ utc: Int64) -> Bool {
    let seconds = utc / 1_000_000_000
    do throws(Status) { try Clock.setUTC(trap, seconds: UInt64(seconds), counter: Clock.now()) } catch { return false }
    line = MachineClock.said(how, seconds)
    isSet = true
    print("time: \(how): \(RTC.text(unixSeconds: seconds))")
    return true
  }
}
