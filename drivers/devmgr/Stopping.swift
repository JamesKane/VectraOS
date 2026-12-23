// SPDX-License-Identifier: BSD-3-Clause

// How devmgr tells a driver host to stop its device (DriverHost's HostNotice):
// a Signal it raises for each host, and one it hears the answer on. The order
// the hosts are told in is DevMgr's Quiesce.swift.

import DevMgr
import DevMgrPCI
import DriverHost
import Launch
import Sys

final class Notices: @unchecked Sendable {
  let book = Locked(NoticeBook())
  /// The grants of the hosts that run and have a Stream.
  let streams = Locked<[(id: UInt64, service: String)]>([])
  /// The machine is stopping: a host that starts gets no device.
  let stopping = Locked(false)

  /// The two ends of a host's in `domain`, which grant `id` starts. A host
  /// that can't be given them is ended without being asked.
  func add(_ id: UInt64, _ service: String, stream: Bool, to domain: UInt64, into block: inout StartupBuilder) {
    if stream { streams.withLock { $0.append((id, service)) } }
    do throws(Status) { try make(id, service, to: domain, into: &block) } catch {
      Log.warning("devmgr: \(service): it can't be told to stop its device: \(error.rawValue)")
    }
  }

  private func make(_ id: UInt64, _ service: String, to domain: UInt64, into block: inout StartupBuilder) throws(Status) {
    let ask = try Signal.create(), heard = try Signal.create()
    let bell = try Doorbell.create(signal: heard, ring: HostNotice.stopped, gone: HostNotice.gone)
    let its = sys(Call.capCopy, ask.raw, (Rights.inspect | Rights.wait).bits, domain)
    try its.check()
    block.add(HandleType.pciConfig, argument: HostNotice.ask >> 16, raw: its.r1)
    let rings = sys(Call.capCopy, bell.raw, (Rights.inspect | Rights.ring).bits, domain)
    try rings.check()
    block.add(HandleType.pciConfig, argument: HostNotice.answer >> 16, raw: rings.r1)
    // `bell` closes here: the host's is the last, and its end says so.
    let notice = Notice(service: service, ask: ask.release(), heard: heard.release())
    book.withLock { $0.add(id, notice) }
  }

  /// The host of grant `id` has ended.
  func remove(_ id: UInt64) {
    streams.withLock { list in list.removeAll { $0.id == id } }
    if let n = book.withLock({ $0.end(id) }) { close(n) }
  }

  private func close(_ n: Notice) {
    _ = Handle(raw: n.ask)
    _ = Handle(raw: n.heard)
  }

  /// Asked, `answer` is to follow: the host's ends are kept for it.
  func ask(_ service: String) -> Bool {
    guard let n = book.withLock({ $0.ask(service) }) else { return false }
    let bell = Handle(raw: n.ask)
    let raised = (try? Signal.raise(bell, 1)) != nil
    _ = bell.release()
    if !raised, let n = book.withLock({ $0.read(service) }) { close(n) }
    return raised
  }

  /// The answer of the host that was asked, which may have ended since.
  func answer(_ service: String, deadline: Int64) -> HostAnswer {
    guard let n = book.withLock({ $0.asked(service) }) else { return .gone }
    let heard = Handle(raw: n.heard)
    var answer = HostAnswer.late
    if let bits = try? Signal.wait(heard, mask: HostNotice.stopped | HostNotice.gone, deadline: UInt64(max(deadline, 2))) {
      answer = bits & HostNotice.stopped != 0 ? .stopped : .gone
    }
    _ = heard.release()
    if let n = book.withLock({ $0.read(service) }) { close(n) }
    return answer
  }
}

/// What carries the order out.
struct Stopper: DeviceStopper {
  let launcher: Launcher
  let notices: Notices
  /// How many ended hosts of a service left memory its device may use.
  let kept: @Sendable (String) -> Int
  let bus: BusManager
  let power: DevicePower

  func memory(_ service: String) -> DeviceMemory {
    // One that ended with 0, having found no device or been told to stop, says that nothing is under way (driver(6)).
    if kept(service) > 0 { return launcher.state(of: service).map { same($0, "exited 0") } ?? false ? .none : .left }
    return notices.streams.withLock { list in list.contains { same($0.service, service) } } ? .held : .none
  }
  func ask(_ service: String) -> Bool { notices.ask(service) }
  func answer(_ service: String, deadline: Int64) -> HostAnswer { notices.answer(service, deadline: deadline) }
  func end(_ service: String) { _ = try? launcher.end(service) }
  func stopMastering() { bus.quiesce() }
  func reset(_ service: String) -> Bool { power.stop(service) }
  func cut(_ service: String) -> Bool {
    let off = power.cut(service)
    if off { Log.warning("devmgr: \(service) didn't say that its device stopped: its power is off") }
    return off
  }
}
