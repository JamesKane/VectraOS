// SPDX-License-Identifier: BSD-3-Clause

// Checks of the component review's findings in devmgr (docs/review.md): each
// states what should hold.

@testable import DevMgr
import DeviceTreeBus
import Dispatch
import IPC
import Launch
import Node
import PCI
import Sys
import TDACPI
import Testing

/// Records what the power order asks of its actuator, supplies and host.
private final class Calls: PowerActuator, SupplyHolder, HostControl, @unchecked Sendable {
  var log: [String] = []
  func run(_ a: PowerAction) -> Bool {
    log.append(a.line)
    return true
  }
  func end(_ service: String, deadlineNs: Int64) -> Bool {
    log.append("supplies end")
    return true
  }
  func renew(_ service: String) { log.append("supplies renew") }
  func endHost(_ service: String) { log.append("host end") }
  func startHost(_ service: String) -> Bool {
    log.append("host start")
    return true
  }
}

/// `power DEVICE on` for a device that is on pulses its reset under the
/// running driver, its supplies still bound and its host never ended.
@Test func powerOnForADeviceThatIsOnTouchesNothing() {
  let calls = Calls()
  var c = PowerController(now: { 0 })
  c.devices = [PowerDevice(service: "mali", path: "\\_SB_.GPU_",
                           steps: [.domain(21), .reset(service: "rst", index: 9)], pulse: 20, state: "on")]
  _ = c.restore(0, calls, supplies: calls, host: calls)
  #expect(calls.log == [])
}

/// An RMRR that names 32 or more endpoints a unit covers: its scope length
/// doesn't fit the descriptor's byte, and devmgr must not trap on it.
@Test func aReservedRangeNaming32EndpointsDoesNotTrap() async {
  await #expect(processExitsWith: .success) {
    func le(_ v: UInt64, _ bytes: Int) -> [UInt8] { (0..<bytes).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }
    // One INCLUDE_PCI_ALL unit and an RMRR for 32 endpoints.
    let unit = le(0, 2) + le(16, 2) + [1, 0] + le(0, 2) + le(0xFED9_0000, 8)
    var scopes: [UInt8] = []
    for d in 0..<32 { scopes += [1, 8, 0, 0, 0, 0, UInt8(d), 0] }
    let rmrr = le(1, 2) + le(UInt64(24 + scopes.count), 2) + le(0, 2) + le(0, 2) + le(0x7F00_0000, 8)
      + le(0x7F00_FFFF, 8) + scopes
    var b = Array("DMAR".utf8) + [UInt8](repeating: 0, count: 32) + [38, 1] + [UInt8](repeating: 0, count: 10) + unit + rmrr
    for i in 0..<4 { b[4 + i] = UInt8(truncatingIfNeeded: b.count >> (8 * i)) }
    b[9] = 0 &- b.reduce(0, &+)
    let t = try! Table(b)
    _ = IOMMUs.units(TableSet([t]), functions: [])
  }
}

/// The last page of the address space: the page after it doesn't fit, and two
/// hosts must still not both have it.
@Test func theLastPageIsOneHostsToo() {
  let ledger = PageLedger()
  #expect(ledger.claim(host: "a", [(0xFFFF_FFFF_FFFF_F000, 0x1000, true)]) == nil)
  #expect(ledger.claim(host: "b", [(0xFFFF_FFFF_FFFF_F000, 0x10, true)]) != nil)
}

/// A device outside a cycle of providers, listed before it: it starts after
/// its provider, though the cycle has to be broken somewhere.
@Test func aConsumerOfACycleStartsAfterItsProvider() {
  // 0 uses 1; 1 and 2 use each other.
  let order = Links.order([[1], [2], [1]])
  #expect(order.firstIndex(of: 1)! < order.firstIndex(of: 0)!)
}

/// One grant that fails (the SMC's memory, which platformGrants goes on
/// without) leaves the host's earlier pages recorded: it still has them.
@Test func aFailedGrantKeepsTheHostsEarlierPages() {
  let ledger = PageLedger()
  #expect(ledger.claim(host: "scmi", [(0x6590000, 0x1000, true)]) == nil)
  var mmios = MMIOGrants(ledger: ledger, host: "scmi")
  let parent = try! Port.create()
  // The hosted kernel refuses every resource, as the kernel refuses some.
  #expect(throws: Status.self) { _ = try mmios.make(parent: parent, base: 0x8438_0000, size: 0x80, name: "smc", exclusive: true) }
  #expect(ledger.grants.contains(PageGrant(host: "scmi", base: 0x6590000, size: 0x1000, exclusive: true)))
}

/// A second range inside pages the host holds is granted as a duplicate of
/// the first range's handle, which says the first range: the driver maps the
/// wrong registers (the Sky1's CIXH2030 has ranges at 0x9000310 and
/// 0x9000400). A fix that says the range some other way changes this check.
@Test func aSecondRangeInAPageIsNotTheFirstRangesHandle() throws {
  let first = try Port.create()
  let koid = try first.info().koid
  var mmios = MMIOGrants(ledger: PageLedger(), host: "h")
  let raw = first.release()
  mmios.held.append((0x900_0000, 0x900_1000, raw))  // as `make` leaves 0x9000310+4
  let second = Handle(raw: try mmios.make(parent: Handle(raw: 0), base: 0x900_0400, size: 4, name: "h", exclusive: true))
  #expect(try second.info().koid != koid)
}

/// Serves an empty tree and nothing else.
private let server = ProgramEntry { start in
  do throws(Status) {
    let dispatcher = try IPCDispatcher()
    let tree = NodeTree(dispatcher: dispatcher)
    guard let export = start.export() else { Process.exit(code: 98) }
    try tree.serve(export)
    try dispatcher.run()
  } catch {
    Process.exit(code: 99)
  }
}

/// `end` while the service's restart is being made (its old instance seen
/// gone, the new one not yet a process): it must stay ended, as `power off`
/// and a warm boot take it to be. `extraStartup` holds the restart there.
@Test func endDuringARestartLeavesTheServiceDown() throws {
  let launcher = try Launcher(programs: [("server", server)], rootJob: try Job.root())
  let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
  let instances = Locked(0)
  launcher.extraStartup = { (_: String, _: Startup) in
    let n = instances.withLock { n in
      n += 1
      return n
    }
    if n == 2 {
      entered.signal()
      gate.wait()
    }
  }
  try launcher.start([(path: "m", text: "service s\nprogram server\nexport\nrestart on-failure\n")])
  try launcher.kill("s")
  entered.wait()
  let thread = try Thread.spawn {
    _ = try? launcher.end("s")
    ended.signal()
  }
  _ = ended.wait(timeout: .now() + 1)
  gate.signal()
  let deadline = Clock.monotonic() + 2_000_000_000
  var ran = false
  while !ran && Clock.monotonic() < deadline {
    ran = launcher.status.utf8.starts(with: "s running".utf8)
    sleep(until: Clock.monotonic() + 1_000_000)
  }
  try Thread.join(thread)
  #expect(!ran, "\(launcher.status)")
}
