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
//
// A platform device that has DMA, and that neither its host nor a reset is known
// to have stopped, may still be writing: it is named apart, and the memory is
// then no other kernel's to use. (A PCI function can't be: its bus mastering is off.)

/// How a host took the notice.
public enum HostAnswer: Equatable, Sendable { case stopped, gone, late }

/// The memory a platform device may use: none; its running host's; or what one
/// that failed left, which no host since has made sure of.
public enum DeviceMemory: Equatable, Sendable { case none, held, left }

/// What became of the devices, as services: those that didn't answer in time, in
/// the order they were asked, and those whose device may still be writing.
public struct Quieted: Equatable, Sendable {
  public var late: [String] = [], writing: [String] = []
}

public protocol DeviceStopper {
  func memory(_ service: String) -> DeviceMemory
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
  /// them: the launcher says after 5 s that it waits.
  public static let patience: Int64 = 2_000_000_000, providersPatience: Int64 = 500_000_000

  /// `platform` are the hosts of the devices that aren't PCI's, `providers` those
  /// that other devices are powered and reset through.
  public static func run<S: DeviceStopper>(_ s: S, hosts: [String], platform: [String], providers: [String], now: () -> Int64) -> Quieted {
    var out = Quieted()
    var first: [String] = [], last: [String] = [], stopped: [String] = []
    // Before any host ends, which gives its memory up.
    var using: [(service: String, memory: DeviceMemory)] = []
    for p in platform { using.append((p, s.memory(p))) }
    for h in hosts {
      var provides = false
      for p in providers where same(p, h) { provides = true }
      if provides { last.append(h) } else { first.append(h) }
    }
    stop(s, first, deadline: now() + patience, &out.late, &stopped)
    s.stopMastering()
    var reset: [Bool] = []
    for p in platform { reset.append(s.reset(p)) }
    stop(s, last, deadline: now() + providersPatience, &out.late, &stopped)
    for (i, u) in using.enumerated() where !reset[i] && u.memory != .none {
      var said = false
      for h in stopped where same(h, u.service) { said = true }
      if u.memory == .left || !said { out.writing.append(u.service) }
    }
    return out
  }

  /// Asks `hosts`, waits for them and ends them; which were `late`, and which `stopped` their device.
  static func stop<S: DeviceStopper>(_ s: S, _ hosts: [String], deadline: Int64, _ late: inout [String], _ stopped: inout [String]) {
    var asked: [String] = []
    for h in hosts where s.ask(h) { asked.append(h) }
    for h in asked {
      switch s.answer(h, deadline: deadline) {
      case .stopped: stopped.append(h)
      case .late: late.append(h)
      case .gone: break
      }
    }
    for h in hosts { s.end(h) }
  }
}
