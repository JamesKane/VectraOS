// SPDX-License-Identifier: BSD-3-Clause

// How fast each core's clock runs, before and after a change of its level: the
// time of a chain of dependent multiplies on that core. A machine may have
// cores of two kinds, and a thread can't be kept to one, so a time counts
// only when it is known which core it was, and that nothing else ran there
// meanwhile. The support page tells both (Load.turn): a core's count moves
// each time it takes up a thread, this one's too when it yields. Two times of
// one core then differ only as its clock did.

import Sys

/// The best time each core took, in picoseconds a multiply; 0 for a core
/// that was never caught.
struct CoreTimes {
  var best: [Int64]

  /// Taken by a thread for each core, all at once, so that each core gets one.
  static func take(for nanoseconds: Int64) -> CoreTimes {
    let cores = Load.cores
    let times = Locked([Int64](repeating: 0, count: cores)), left = Locked(cores)
    let until = Clock.monotonic() + nanoseconds
    for _ in 0..<cores {
      let started = (try? Thread.spawn {
        while Clock.monotonic() < until {
          guard let (core, time) = one() else { continue }
          times.withLock { if $0[core] == 0 || time < $0[core] { $0[core] = time } }
        }
        left.withLock { $0 -= 1 }
      })?.release()
      if started == nil { left.withLock { $0 -= 1 } }
    }
    while left.withLock({ $0 }) > 0 { sleep(until: Clock.monotonic() + 1_000_000) }
    return CoreTimes(best: times.withLock { $0 })
  }

  /// One time, and its core; nil if the thread was moved or interrupted by
  /// another, or its core can't be told.
  static func one() -> (core: Int, time: Int64)? {
    // The core this thread is on is the one that took up a thread at each of its yields.
    var mine: [Bool] = []
    for core in 0..<Load.cores { mine.append(Load.turn(core: core).running) }
    for _ in 0..<4 {
      let before = UInt64(Clock.monotonic())
      _ = sys(Call.sched, SchedOp.yield)
      for core in 0..<mine.count where mine[core] {
        let t = Load.turn(core: core)
        mine[core] = t.running && t.since >= before
      }
    }
    guard let core = mine.firstIndex(of: true), !mine[(core + 1)...].contains(true) else { return nil }
    let turn = Load.turn(core: core), t0 = Clock.monotonic()
    let n = 100_000, x = chain(n, UInt64(truncatingIfNeeded: t0) | 1)
    let time = Clock.monotonic() - t0
    guard Load.turn(core: core).number == turn.number, turn.running, x != 0 else { return nil }
    return (core, time * 1000 / Int64(n))
  }

  /// Each core's clock against what it was at `earlier`, as `core <n> <ratio>`
  /// words, and the least and the most of them.
  func against(_ earlier: CoreTimes) -> (cores: Int, least: String, most: String, each: String) {
    var ratios: [Int64] = [], each = ""
    for core in 0..<best.count where best[core] > 0 && earlier.best[core] > 0 {
      let r = earlier.best[core] * 100 / best[core]
      ratios.append(r)
      each += " \(core):" + Self.hundredths(r)
    }
    return (ratios.count, Self.hundredths(ratios.min() ?? 0), Self.hundredths(ratios.max() ?? 0), each)
  }

  static func hundredths(_ v: Int64) -> String {
    let part = v % 100
    return "\(v / 100)." + (part < 10 ? "0" : "") + "\(part)"
  }
}
