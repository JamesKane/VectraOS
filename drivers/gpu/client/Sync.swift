// SPDX-License-Identifier: BSD-3-Clause

// A context's syncs: counters of ours (sys-counter(2)) that the driver
// raises, and we do too.

import Sys

final class SyncCounter: @unchecked Sendable {
  let counter: Counter

  init(_ initial: UInt64) throws(Status) {
    counter = try Counter.create()
    if initial > 0 { try counter.add(Int64(initial)) }
  }

  /// The page and the Signal to give the driver.
  func handles() -> (page: UInt64, signal: UInt64)? {
    guard let pair = try? counter.duplicate() else { return nil }
    var page: Handle?, signal: Handle?
    pair.take(memory: &page, signal: &signal)
    guard let page = page.take(), let signal = signal.take() else { return nil }
    return (page.release(), signal.release())
  }

  var value: UInt64 { UInt64(max(counter.read(), 0)) }

  /// A timeline only goes up: raised by the difference.
  func raise(to value: UInt64) {
    let now = counter.read()
    if Int64(value) > now { try? counter.add(Int64(value) - now) }
  }

  /// Whichever of `syncs` first reaches its value, or all of them; false at `deadline` (monotonic ns, `infiniteDeadline` for none).
  ///
  /// A counter's Signal wakes one waiter, which takes the bit, and several threads may wait on one sync: each looks again every
  /// 5 ms, so a wake that another took costs that at most.
  static func wait(_ syncs: [(sync: SyncCounter, value: UInt64)], any: Bool, deadline: Int64) -> Bool {
    func reached() -> Bool {
      any ? syncs.contains { $0.sync.value >= $0.value } : syncs.allSatisfy { $0.sync.value >= $0.value }
    }
    if syncs.isEmpty { return !any }
    var next = 0
    while !reached() {
      let now = Clock.monotonic()
      guard now < deadline else { return false }
      // One not there yet; with `any`, each in turn. None: they came since `reached` looked, which looks again.
      var looked = 0
      while looked < syncs.count, syncs[next].sync.value >= syncs[next].value {
        next = (next + 1) % syncs.count
        looked += 1
      }
      if looked == syncs.count { continue }
      let s = syncs[next]
      try? s.sync.counter.wait(until: Int64(min(s.value, UInt64(Int64.max))), deadline: min(deadline, now + (any && syncs.count > 1 ? 1_000_000 : 5_000_000)))
      if any { next = (next + 1) % syncs.count }
    }
    return true
  }
}

/// A timeout from now as a deadline.
func deadline(after nanoseconds: UInt64) -> Int64 {
  nanoseconds >= UInt64(Int64.max) - UInt64(Clock.monotonic()) ? .max : Clock.monotonic() + Int64(nanoseconds)
}
