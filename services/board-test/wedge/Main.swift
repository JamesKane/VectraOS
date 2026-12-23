// SPDX-License-Identifier: BSD-3-Clause

// bin/wedge: a program that never ends, whose two threads wait for nothing, so
// that the kernel's stuck report (athanor.watchdog=) has waits that can be told
// from every other: one thread on a signal nothing raises, for the bits
// 0x5ed9e, the other on a word nothing wakes, at 0x407ed9e000.

import Sys

@main struct Wedge {
  static let bits: UInt64 = 0x5ed9e
  static let place: UInt64 = 0x40_7ed9_e000

  static func main() {
    do throws(Status) {
      let signal = try Signal.create()
      let page = try Memory.create(pages: 1)
      let mapped = sys(Call.vmMap, Process.own, page.raw, 0, 4096, place, Prot.read | Prot.write)
      try mapped.check()
      guard mapped.r1 == place, let word = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(place)) else { throw .invalid }
      _ = try Thread.spawn { _ = try? Signal.wait(signal, mask: bits) }.release()
      print("wedge: waiting for nothing")
      while true { try unsafe Futex.wait(word, current: 0) }
    } catch {
      print("wedge: FAILED: \(error.rawValue)")
      Process.exit(code: 1)
    }
  }
}
