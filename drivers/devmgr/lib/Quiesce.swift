// SPDX-License-Identifier: BSD-3-Clause

// Before the machine restarts, turns off or runs another kernel, every device
// stops: one with a program of its own (a GPU's microcontroller) may not be reset
// with the machine, and would write on into memory that is the next system's. The
// order, over what carries it out, so that a host test drives it:
//
//   1. every driver host is asked to stop its device, all at once, and waited
//      for together: one that hasn't answered when the time is up is named and
//      passed over;
//   2. those hosts end, answered or not, so none touches its device again;
//   3. every PCI function's bus mastering goes off;
//   4. the platform devices that have resets are reset, as a dead driver's are;
//   5. the hosts those resets went through (the SCMI agent, the clock and reset
//      controllers' drivers) are asked, waited for and ended last.

/// How a host took the notice.
public enum HostAnswer: Equatable, Sendable { case stopped, gone, late }

public protocol DeviceStopper {
  /// Tells `service`'s host. False where there is none to tell.
  func ask(_ service: String) -> Bool
  /// Its answer, waited for until `deadline` (monotonic ns).
  func answer(_ service: String, deadline: Int64) -> HostAnswer
  /// Ends its host for good.
  func end(_ service: String)
  func stopMastering()
  /// Resets `service`'s device, its host gone: whether it has stopped.
  func reset(_ service: String) -> Bool
}

public enum Quiesce {
  /// What all the hosts have together, in nanoseconds, and the providers after
  /// them: the launcher waits 5 s for the whole.
  public static let patience: Int64 = 2_000_000_000, providersPatience: Int64 = 500_000_000

  /// The services passed over, in the order they were asked. `platform` are the
  /// hosts whose devices have resets of devmgr's, `providers` those that other
  /// devices are powered and reset through.
  public static func run<S: DeviceStopper>(_ s: S, hosts: [String], platform: [String], providers: [String], now: () -> Int64) -> [String] {
    var first: [String] = [], last: [String] = []
    for h in hosts {
      var provides = false
      for p in providers where same(p, h) { provides = true }
      if provides { last.append(h) } else { first.append(h) }
    }
    var late = stop(s, first, deadline: now() + patience)
    s.stopMastering()
    for p in platform { _ = s.reset(p) }
    late += stop(s, last, deadline: now() + providersPatience)
    return late
  }

  /// Asks `hosts`, waits for them and ends them; those that didn't answer.
  static func stop<S: DeviceStopper>(_ s: S, _ hosts: [String], deadline: Int64) -> [String] {
    var asked: [String] = [], late: [String] = []
    for h in hosts where s.ask(h) { asked.append(h) }
    for h in asked where s.answer(h, deadline: deadline) == .late { late.append(h) }
    for h in hosts { s.end(h) }
    return late
  }
}
