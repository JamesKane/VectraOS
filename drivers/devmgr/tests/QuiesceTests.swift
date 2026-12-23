// SPDX-License-Identifier: BSD-3-Clause

@testable import DevMgr
import Testing

/// Hosts that note what is done to them, with a clock that a late one runs out.
private final class Machine: DeviceStopper, @unchecked Sendable {
  var log: [String] = []
  var clock: Int64 = 0
  var late: Set<String> = []
  var gone: Set<String> = []
  /// Asked, they end without an answer; and whose power stays on.
  var silent: Set<String> = [], stuck: Set<String> = []
  var using: [String: DeviceMemory] = [:]
  var unresettable: Set<String> = []

  func memory(_ s: String) -> DeviceMemory { using[s] ?? .none }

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
    return !unresettable.contains(s)
  }
  func cut(_ s: String) -> Bool {
    log.append("cut \(s)")
    return !stuck.contains(s)
  }
}

@Test func hostsStopThenTheBusThenTheResetsAndTheirProvidersLast() {
  let m = Machine()
  let passedOver = Quiesce.run(m, hosts: ["scmi", "disk", "gpu"], platform: ["scmi", "gpu"], own: ["gpu"], providers: ["scmi", "scmi"], now: { m.clock })
  #expect(passedOver == Quieted())
  #expect(m.log == ["ask disk", "ask gpu", "disk answers", "gpu answers", "end disk", "end gpu", "bus mastering off",
                    "reset scmi", "reset gpu", "ask scmi", "scmi answers", "end scmi"])
}

@Test func lateHostsShareOneBoundAndAreEndedAllTheSame() {
  let m = Machine()
  m.late = ["a", "c"]
  let passedOver = Quiesce.run(m, hosts: ["a", "b", "c"], platform: ["a"], own: [], providers: [], now: { m.clock })
  #expect(passedOver == Quieted(late: ["a", "c"]))
  #expect(m.clock == Quiesce.patience, "each had a wait of its own")
  #expect(m.log == ["ask a", "ask b", "ask c", "a is late", "b answers", "c is late", "end a", "end b", "end c", "bus mastering off", "reset a"])
}

@Test func aHostThatHasGoneIsNotWaitedForAndItsDeviceIsReset() {
  let m = Machine()
  m.gone = ["gpu"]
  #expect(Quiesce.run(m, hosts: ["gpu"], platform: ["gpu"], own: [], providers: [], now: { m.clock }) == Quieted())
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
      m.using = ["gpu": .held]
      let came = Quiesce.run(m, hosts: ["scmi", "gpu", "uart"], platform: ["gpu", "uart"], own: ["gpu"], providers: ["scmi"], now: { m.clock })
      #expect(came == Quieted(late: how == "late" ? ["gpu"] : [], writing: stuck ? [StillWriting("gpu", how == "late" ? .late : .ended, pastReset: true)] : []), "\(how)")
      #expect(Array(m.log.suffix(5)) == ["cut gpu", "reset uart", "ask scmi", "scmi answers", "end scmi"], "\(how)")
    }
  }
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
  let done = Quiesce.run(m, hosts: all, platform: all, own: [], providers: ["left"], now: { m.clock })
  #expect(done == Quieted(late: ["late", "reset", "dumb"], writing: [StillWriting("late", .late), StillWriting("gone", .ended), StillWriting("left", .left)]))
}

@Test func theBoundsFitInWhatTheLauncherWaits() {
  #expect(Quiesce.patience + Quiesce.providersPatience < 5_000_000_000)
}

/// Hosts told together answer and end together, before the first answer is
/// read: what each said is found all the same, and only one that ended
/// without a word counts as writing.
@Test func anAnswerOutlivesItsHost() {
  final class Quick: DeviceStopper, @unchecked Sendable {
    var book = NoticeBook(), rung: Set<UInt64> = [], closed: [UInt64] = []
    let hosts: [String]
    init(_ hosts: [String]) {
      self.hosts = hosts
      for (i, h) in hosts.enumerated() { book.add(UInt64(i), Notice(service: h, ask: UInt64(100 + i), heard: UInt64(200 + i))) }
    }
    func ask(_ s: String) -> Bool {
      guard let n = book.ask(s) else { return false }
      if s != "mute" { rung.insert(n.heard) }
      // The last has been told: all of them end.
      if s == hosts.last { for i in hosts.indices { if let n = book.end(UInt64(i)) { closed.append(n.heard) } } }
      return true
    }
    func answer(_ s: String, deadline: Int64) -> HostAnswer {
      guard let n = book.asked(s), !closed.contains(n.heard) else { return .gone }
      if let done = book.read(s) { closed.append(done.heard) }
      return rung.contains(n.heard) ? .stopped : .gone
    }
    func memory(_ s: String) -> DeviceMemory { .held }
    func end(_ s: String) {}
    func stopMastering() {}
    func reset(_ s: String) -> Bool { false }
    func cut(_ s: String) -> Bool { false }
  }
  let all = ["x0", "x1", "x2", "mute", "x3"]
  let m = Quick(all)
  #expect(Quiesce.run(m, hosts: all, platform: all, own: [], providers: [], now: { 0 }) == Quieted(writing: [StillWriting("mute", .ended)]))
  #expect(m.closed == [200, 201, 202, 203, 204], "each is closed once its answer is read")
}

@Test func aNoticeIsKeptOnlyForAnAnswerToCome() {
  let old = Notice(service: "a", ask: 1, heard: 2), new = Notice(service: "a", ask: 3, heard: 4)
  var book = NoticeBook()
  book.add(7, old)
  #expect(book.asked("a") == nil && book.ask("b") == nil)
  let unasked = book.end(7)
  #expect(unasked == old && book.ask("a") == nil)
  // Read before the host ends, the notice is closed at its end; a next host of the service isn't taken for the one asked.
  book.add(8, old)
  _ = book.ask("a")
  let early = book.end(8)
  book.add(9, new)
  #expect(early == nil && book.asked("a") == old)
  let read = book.read("a")
  #expect(read == old && book.asked("a") == nil)
  let next = book.ask("a"), unread = book.read("a"), ended = book.end(9)
  #expect(next == new && unread == nil && ended == new)
}
