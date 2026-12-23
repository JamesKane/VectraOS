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
//      stopped has its power cut;
//   5. the hosts those resets went through (the SCMI agent, the clock and reset
//      controllers' drivers) are asked, waited for and ended last.
//
// A platform device that has DMA, and that neither its host, a reset nor the loss
// of its power is known to have stopped, may still be writing: it is named apart,
// and the memory is then no other kernel's to use. (A PCI function can't be: its bus mastering is off.)

/// How a host took the notice: `gone` is one that ended without saying that its device has stopped.
public enum HostAnswer: Equatable, Sendable { case stopped, gone, late }

/// The memory a platform device may use: none; its running host's; or what one
/// that failed left, which no host since has made sure of.
public enum DeviceMemory: Equatable, Sendable { case none, held, left }

/// A device that may still be writing.
public struct StillWriting: Equatable, Sendable {
  /// Why: its host didn't answer in time; it ended without saying that the
  /// device has stopped; or an earlier one failed and left memory with it.
  public enum Why: Equatable, Sendable { case late, ended, left }
  public var service: String, why: Why
  /// It runs a program of its own, which the machine's reset needn't stop: only its power does.
  public var pastReset: Bool
  public init(_ service: String, _ why: Why, pastReset: Bool = false) { (self.service, self.why, self.pastReset) = (service, why, pastReset) }
  /// A line of `ctl` (devmgr(8)): the service, and what stops its device for sure.
  public var line: String { service + (pastReset ? " power\n" : " reset\n") }
  /// For the log.
  public var text: String {
    var out = service
    switch why {
    case .late: out += ": its driver didn't answer in time"
    case .ended: out += ": its driver ended without saying that it stopped"
    case .left: out += ": an earlier driver of it failed"
    }
    return out + ", so its device may still be writing: "
      + (pastReset ? "a reset needn't stop it: turn the power off before another system starts" : "no other kernel can start in this one's place")
  }
}

/// What became of the devices: the services that didn't answer in time, in the
/// order they were asked, and those whose device may still be writing.
public struct Quieted: Equatable, Sendable {
  public var late: [String] = []
  public var writing: [StillWriting] = []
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
  /// Cuts the power of `service`'s device, its host gone: whether it is off.
  func cut(_ service: String) -> Bool
}

public enum Quiesce {
  /// What all the hosts have together, in nanoseconds, and the providers after
  /// them: the launcher says after 5 s that it waits.
  public static let patience: Int64 = 2_000_000_000, providersPatience: Int64 = 500_000_000

  /// `platform` are the hosts of the devices that aren't PCI's, `own` those of
  /// them whose device runs a program of its own in memory no IOMMU keeps it to,
  /// `providers` those that other devices are powered and reset through.
  public static func run<S: DeviceStopper>(_ s: S, hosts: [String], platform: [String], own: [String], providers: [String],
                                           now: () -> Int64) -> Quieted {
    var out = Quieted()
    var first: [String] = [], last: [String] = [], stopped: [String] = []
    // Before any host ends, which gives its memory up.
    var using: [(service: String, memory: DeviceMemory)] = []
    for p in platform { using.append((p, s.memory(p))) }
    for h in hosts {
      if has(providers, h) { last.append(h) } else { first.append(h) }
    }
    stop(s, first, deadline: now() + patience, &out.late, &stopped)
    s.stopMastering()
    var quiet: [Bool] = []
    for u in using {
      let cuts = has(own, u.service) && mayWrite(u.memory, said: has(stopped, u.service))
      quiet.append(cuts ? s.cut(u.service) : s.reset(u.service))
    }
    stop(s, last, deadline: now() + providersPatience, &out.late, &stopped)
    for (i, u) in using.enumerated() where !quiet[i] && mayWrite(u.memory, said: has(stopped, u.service)) {
      let why: StillWriting.Why = u.memory == .left ? .left : has(out.late, u.service) ? .late : .ended
      out.writing.append(StillWriting(u.service, why, pastReset: has(own, u.service)))
    }
    return out
  }

  /// Whether a device with `memory` may be writing it, by what its host `said`:
  /// one that has only a dead host's memory yet knows nothing of that.
  static func mayWrite(_ memory: DeviceMemory, said stopped: Bool) -> Bool { memory == .left || memory == .held && !stopped }

  static func has(_ list: [String], _ name: String) -> Bool {
    for l in list where same(l, name) { return true }
    return false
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
