// SPDX-License-Identifier: BSD-3-Clause

// devmgr's notice to a driver host that the machine is about to restart, turn
// off or run another kernel, or that its device's power is: the host runs what
// its driver added to `HostShutdown.shared`, answers, and exits. It hears it on
// a Signal, and answers by a doorbell, whose going says the host has ended. Both
// come with the device's handles, under the numbers of a configuration window's
// that no function has.

import Sys

public enum HostNotice {
  /// The Signal devmgr raises bit 1 of.
  public static let ask = HandleType.info(HandleType.pciConfig, 0x8000)
  /// The doorbell that rings once the device has stopped, and not if a step says it hasn't.
  public static let answer = HandleType.info(HandleType.pciConfig, 0x8001)
  /// The bits devmgr hears of it: the device has stopped, the host has gone.
  public static let stopped: UInt64 = 1, gone: UInt64 = 2

  /// Waits for the notice on a thread of its own. The handles are there once.
  static func listen(_ take: (UInt32) -> UInt64?) {
    guard let ask = take(ask), let answer = take(answer) else { return }
    _ = try? Thread.spawn {
      let bell = Handle(raw: ask), done = Handle(raw: answer)
      guard (try? Signal.wait(bell, mask: 1)) != nil else { return }  // devmgr has ended
      HostShutdown.shared.run()
      // Unrung, its end tells devmgr that the device wasn't stopped.
      let failed = HostShutdown.shared.failed
      if !failed { try? Doorbell.ring(done) }
      Process.exit(code: failed ? 1 : 0)
    }.release()
  }
}
