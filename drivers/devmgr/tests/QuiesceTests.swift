// SPDX-License-Identifier: BSD-3-Clause

@testable import DevMgr
import Testing

/// Hosts that note what is done to them, with a clock that a late one runs out.
private final class Machine: DeviceStopper, @unchecked Sendable {
  var log: [String] = []
  var clock: Int64 = 0
  var late: Set<String> = []
  var gone: Set<String> = []
  var using: [String: DeviceMemory] = [:]
  var unresettable: Set<String> = []

  func memory(_ s: String) -> DeviceMemory { using[s] ?? .none }

  func ask(_ s: String) -> Bool {
    if gone.contains(s) { return false }
    log.append("ask \(s)")
    return true
  }
  func answer(_ s: String, deadline: Int64) -> HostAnswer {
    guard late.contains(s) else {
      log.append("\(s) answers")
      return .stopped
    }
    clock = max(clock, deadline)
    log.append("\(s) is late")
    return .late
  }
  func end(_ s: String) { log.append("end \(s)") }
  func stopMastering() { log.append("bus mastering off") }
  func reset(_ s: String) -> Bool {
    log.append("reset \(s)")
    return !unresettable.contains(s)
  }
}

@Test func hostsStopThenTheBusThenTheResetsAndTheirProvidersLast() {
  let m = Machine()
  let passedOver = Quiesce.run(m, hosts: ["scmi", "disk", "gpu"], platform: ["scmi", "gpu"], providers: ["scmi", "scmi"], now: { m.clock })
  #expect(passedOver == Quieted())
  #expect(m.log == ["ask disk", "ask gpu", "disk answers", "gpu answers", "end disk", "end gpu", "bus mastering off",
                    "reset scmi", "reset gpu", "ask scmi", "scmi answers", "end scmi"])
}

@Test func lateHostsShareOneBoundAndAreEndedAllTheSame() {
  let m = Machine()
  m.late = ["a", "c"]
  let passedOver = Quiesce.run(m, hosts: ["a", "b", "c"], platform: ["a"], providers: [], now: { m.clock })
  #expect(passedOver == Quieted(late: ["a", "c"]))
  #expect(m.clock == Quiesce.patience, "each had a wait of its own")
  #expect(m.log == ["ask a", "ask b", "ask c", "a is late", "b answers", "c is late", "end a", "end b", "end c", "bus mastering off", "reset a"])
}

@Test func aHostThatHasGoneIsNotWaitedForAndItsDeviceIsReset() {
  let m = Machine()
  m.gone = ["gpu"]
  #expect(Quiesce.run(m, hosts: ["gpu"], platform: ["gpu"], providers: [], now: { m.clock }) == Quieted())
  #expect(m.log == ["end gpu", "bus mastering off", "reset gpu"])
}

/// Named as still writing: a device with memory that nothing is known to have
/// stopped. One whose host said so, or that was reset, or has no DMA, isn't.
@Test func aDeviceNothingStoppedIsNamed() {
  let all = ["late", "gone", "left", "told", "reset", "dumb"]
  let m = Machine()
  m.late = ["late", "reset", "dumb"]
  m.gone = ["gone"]
  m.unresettable = ["late", "gone", "left", "told", "dumb"]
  m.using = ["late": .held, "gone": .held, "left": .left, "told": .held, "reset": .held]
  let done = Quiesce.run(m, hosts: all, platform: all, providers: ["left"], now: { m.clock })
  #expect(done == Quieted(late: ["late", "reset", "dumb"], writing: ["late", "gone", "left"]))
}

@Test func theBoundsFitInWhatTheLauncherWaits() {
  #expect(Quiesce.patience + Quiesce.providersPatience < 5_000_000_000)
}
