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
//   4. the platform devices that have resets are reset, as a dead driver's are; but
//      one that runs a program of its own and whose host didn't say that it
//      stopped has its power cut, and is named if that fails too;
//   5. the hosts those resets went through (the SCMI agent, the clock and reset
//      controllers' drivers) are asked, waited for and ended last.

/// How a host took the notice: `gone` is one that ended without saying that its device has stopped.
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
  /// Cuts the power of `service`'s device, its host gone: whether it is off.
  func cut(_ service: String) -> Bool
}

public enum Quiesce {
  /// What all the hosts have together, in nanoseconds, and the providers after
  /// them: the launcher waits 5 s for the whole.
  public static let patience: Int64 = 2_000_000_000, providersPatience: Int64 = 500_000_000

  /// What came of it, in the order the hosts were asked.
  public struct Outcome: Equatable, Sendable {
    /// The services that didn't answer in time: passed over.
    public var late: [String]
    /// Those whose device may run on after a reset: neither stopped nor off.
    public var running: [String]
    public init(late: [String] = [], running: [String] = []) { (self.late, self.running) = (late, running) }
  }

  /// `platform` are the hosts whose devices have resets of devmgr's, `own` those
  /// of them that run a program of their own in memory no IOMMU keeps them to, and
  /// `providers` those that other devices are powered and reset through.
  public static func run<S: DeviceStopper>(_ s: S, hosts: [String], platform: [String], own: [String], providers: [String],
                                           now: () -> Int64) -> Outcome {
    var first: [String] = [], last: [String] = []
    for h in hosts {
      var provides = false
      for p in providers where same(p, h) { provides = true }
      if provides { last.append(h) } else { first.append(h) }
    }
    var out = Outcome()
    var (late, stopped) = stop(s, first, deadline: now() + patience)
    s.stopMastering()
    for p in platform {
      if has(own, p), !has(stopped, p) {
        if !s.cut(p) { out.running.append(p) }
      } else {
        _ = s.reset(p)
      }
    }
    out.late = late
    (late, stopped) = stop(s, last, deadline: now() + providersPatience)
    out.late += late
    return out
  }

  static func has(_ list: [String], _ name: String) -> Bool {
    for l in list where same(l, name) { return true }
    return false
  }

  /// Asks `hosts`, waits for them and ends them; those that didn't answer, and
  /// those that said their device has stopped.
  static func stop<S: DeviceStopper>(_ s: S, _ hosts: [String], deadline: Int64) -> (late: [String], stopped: [String]) {
    var asked: [String] = [], late: [String] = [], stopped: [String] = []
    for h in hosts where s.ask(h) { asked.append(h) }
    for h in asked {
      switch s.answer(h, deadline: deadline) {
      case .stopped: stopped.append(h)
      case .late: late.append(h)
      case .gone: break
      }
    }
    for h in hosts { s.end(h) }
    return (late, stopped)
  }
}
