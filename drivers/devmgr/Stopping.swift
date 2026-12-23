// SPDX-License-Identifier: BSD-3-Clause

// How devmgr tells a driver host to stop its device (DriverHost's HostNotice):
// a Signal it raises for each host, and one it hears the answer on. The order
// the hosts are told in is DevMgr's Quiesce.swift.

import DevMgr
import DevMgrPCI
import DriverHost
import Launch
import Sys

/// One running host's ends.
struct Notice {
  let service: String
  /// Raised to ask; the answer, or the host's end, comes on `heard`. Both raw,
  /// kept until the host's grant ends.
  let ask: UInt64
  let heard: UInt64
}

final class Notices: @unchecked Sendable {
  let running = Locked<[(id: UInt64, notice: Notice)]>([])
  /// The machine is stopping: a host that starts gets no device.
  let stopping = Locked(false)

  /// The two ends of a host's in `domain`, which grant `id` starts. A host
  /// that can't be given them is ended without being asked.
  func add(_ id: UInt64, _ service: String, to domain: UInt64, into block: inout StartupBuilder) {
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
    running.withLock { $0.append((id, notice)) }
  }

  /// As the machine stops they are kept: an answer is read after its host's end.
  func remove(_ id: UInt64) {
    if stopping.withLock({ $0 }) { return }
    guard let n = running.withLock({ list in list.firstIndex { $0.id == id }.map { list.remove(at: $0).notice } }) else { return }
    _ = Handle(raw: n.ask)
    _ = Handle(raw: n.heard)
  }

  /// A handle of the caller's own to one end of `service`'s, whose grant may end meanwhile.
  private func copy(_ service: String, _ end: (Notice) -> UInt64) -> Handle? {
    running.withLock { list -> UInt64 in
      for r in list where same(r.notice.service, service) {
        let c = sys(Call.capCopy, end(r.notice), (Rights.inspect | Rights.wait | Rights.raise).bits, Process.own)
        return c.status == 0 ? c.r1 : 0
      }
      return 0
    }.nonzero.map { Handle(raw: $0) }
  }

  func ask(_ service: String) -> Bool {
    guard let bell = copy(service, { $0.ask }) else { return false }
    return (try? Signal.raise(bell, 1)) != nil
  }

  /// A host that has gone with its grant has no notice any more.
  func answer(_ service: String, deadline: Int64) -> HostAnswer {
    guard let heard = copy(service, { $0.heard }) else { return .gone }
    do throws(Status) {
      let bits = try Signal.wait(heard, mask: HostNotice.stopped | HostNotice.gone, deadline: UInt64(max(deadline, 2)))
      return bits & HostNotice.stopped != 0 ? .stopped : .gone
    } catch { return .late }
  }
}

extension UInt64 { var nonzero: UInt64? { self == 0 ? nil : self } }

/// What carries the order out.
struct Stopper: DeviceStopper {
  let launcher: Launcher
  let notices: Notices
  let bus: BusManager
  let power: DevicePower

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
