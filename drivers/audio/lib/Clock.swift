// SPDX-License-Identifier: BSD-3-Clause

// A lent stream's clock: the count of periods the device has finished,
// which the class adds to and the lessee reads and waits on. It is Sys's
// Counter, a page with the count and the Signal raised after each add. The
// class keeps it; the lessee's copy reads the page and waits on the Signal,
// and can change neither.

import Sys

public final class AudioClock: @unchecked Sendable {
#if hasFeature(Embedded)
  let counter: Counter

  /// A new one, at 0: the class's.
  init() throws(Status) { counter = try Counter.create() }

  /// The lessee's: what `clock` answered.
  public init(_ given: consuming AudioLeaseIPC.Clock) throws(Status) {
    var page: Handle?, signal: Handle?
    given.take(page: &page, signal: &signal)
    guard let page = page.take(), let signal = signal.take() else { throw .badHandle }
    counter = try Counter(waiter: page, signal: signal)
  }

  /// The handles for the lessee.
  func lent() throws(Status) -> AudioLeaseIPC.Clock {
    var page: Handle?, signal: Handle?
    try counter.waiter().take(memory: &page, signal: &signal)
    guard let page = page.take(), let signal = signal.take() else { throw .badHandle }
    return AudioLeaseIPC.Clock(page: page, signal: signal)
  }

  func tick() { try? counter.add(1) }

  /// The periods finished since the lease began.
  public var periods: Int64 { counter.read() }

  /// Waits until `periods` is at least `n`, or the monotonic time is
  /// `deadline`: then `timedOut`.
  public func wait(until n: Int64, deadline: Int64) throws(Status) { try counter.wait(until: n, deadline: deadline) }
#else
  // The host's kernel has a counter object: both handles name it.
  let page: Handle
  let signal: Handle

  init() throws(Status) {
    page = try Counter.create()
    signal = try page.duplicate()
  }

  public init(_ given: consuming AudioLeaseIPC.Clock) throws(Status) {
    var p: Handle?, s: Handle?
    given.take(page: &p, signal: &s)
    guard let p = p.take(), let s = s.take() else { throw .badHandle }
    page = p
    signal = s
  }

  func lent() throws(Status) -> AudioLeaseIPC.Clock {
    AudioLeaseIPC.Clock(page: try page.duplicate(), signal: try signal.duplicate())
  }

  func tick() { try? Counter.add(page, 1) }

  public var periods: Int64 { (try? Counter.read(page)) ?? 0 }

  public func wait(until n: Int64, deadline: Int64) throws(Status) { try Counter.wait(signal, until: n, deadline: deadline) }
#endif
}
