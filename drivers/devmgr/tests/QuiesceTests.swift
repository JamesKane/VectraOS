// SPDX-License-Identifier: BSD-3-Clause

import DevMgr
import Testing

/// Hosts that note what is done to them, with a clock that a late one runs out.
private final class Machine: DeviceStopper, @unchecked Sendable {
  var log: [String] = []
  var clock: Int64 = 0
  var late: Set<String> = []
  var gone: Set<String> = []
  /// Asked, they end without an answer; and whose power stays on.
  var silent: Set<String> = [], stuck: Set<String> = []

  func ask(_ s: String) -> Bool {
    if gone.contains(s) { return false }
    log.append("ask \(s)")
    return true
  }
  func answer(_ s: String, deadline: Int64) -> HostAnswer {
    if silent.contains(s) { return .gone }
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
    return true
  }
  func cut(_ s: String) -> Bool {
    log.append("cut \(s)")
    return !stuck.contains(s)
  }
}

@Test func hostsStopThenTheBusThenTheResetsAndTheirProvidersLast() {
  let m = Machine()
  let passedOver = Quiesce.run(m, hosts: ["scmi", "disk", "gpu"], platform: ["scmi", "gpu"], own: ["gpu"], providers: ["scmi", "scmi"], now: { m.clock })
  #expect(passedOver == Quiesce.Outcome())
  #expect(m.log == ["ask disk", "ask gpu", "disk answers", "gpu answers", "end disk", "end gpu", "bus mastering off",
                    "reset scmi", "reset gpu", "ask scmi", "scmi answers", "end scmi"])
}

@Test func lateHostsShareOneBoundAndAreEndedAllTheSame() {
  let m = Machine()
  m.late = ["a", "c"]
  let passedOver = Quiesce.run(m, hosts: ["a", "b", "c"], platform: ["a"], own: [], providers: [], now: { m.clock })
  #expect(passedOver.late == ["a", "c"] && passedOver.running.isEmpty)
  #expect(m.clock == Quiesce.patience, "each had a wait of its own")
  #expect(m.log == ["ask a", "ask b", "ask c", "a is late", "b answers", "c is late", "end a", "end b", "end c", "bus mastering off", "reset a"])
}

@Test func aHostThatHasGoneIsNotWaitedForAndItsDeviceIsReset() {
  let m = Machine()
  m.gone = ["gpu"]
  #expect(Quiesce.run(m, hosts: ["gpu"], platform: ["gpu"], own: [], providers: [], now: { m.clock }) == Quiesce.Outcome())
  #expect(m.log == ["end gpu", "bus mastering off", "reset gpu"])
}

/// One that runs a program of its own loses its power, while what cuts it still
/// runs, unless its host said that it stopped: gone before, ended without an
/// answer, or late.
@Test func aDeviceWithAProgramOfItsOwnThatDidntStopLosesItsPower() {
  for how in ["gone", "silent", "late"] {
    for stuck in [false, true] {
      let m = Machine()
      if how == "gone" { m.gone = ["gpu"] } else if how == "silent" { m.silent = ["gpu"] } else { m.late = ["gpu"] }
      if stuck { m.stuck = ["gpu"] }
      let came = Quiesce.run(m, hosts: ["scmi", "gpu", "uart"], platform: ["gpu", "uart"], own: ["gpu"], providers: ["scmi"], now: { m.clock })
      #expect(came == Quiesce.Outcome(late: how == "late" ? ["gpu"] : [], running: stuck ? ["gpu"] : []), "\(how)")
      #expect(Array(m.log.suffix(5)) == ["cut gpu", "reset uart", "ask scmi", "scmi answers", "end scmi"], "\(how)")
    }
  }
}

@Test func theBoundsFitInWhatTheLauncherWaits() {
  #expect(Quiesce.patience + Quiesce.providersPatience < 5_000_000_000)
}
