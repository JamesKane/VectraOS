// SPDX-License-Identifier: BSD-3-Clause

// Checks of the component review's findings in devmgr (docs/review.md): each
// states what should hold.

@testable import DevMgr
import DeviceTreeBus
import DriverHost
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

/// devmgr's IOMMU list from a DMAR with one INCLUDE_PCI_ALL unit and a
/// reserved range naming `endpoints` of its devices.
private func unitsForAReservedRange(naming endpoints: Int) {
  func le(_ v: UInt64, _ bytes: Int) -> [UInt8] { (0..<bytes).map { UInt8(truncatingIfNeeded: v >> (8 * UInt64($0))) } }
  let unit = le(0, 2) + le(16, 2) + [1, 0] + le(0, 2) + le(0xFED9_0000, 8)
  var scopes: [UInt8] = []
  for d in 0..<endpoints { scopes += [1, 8, 0, 0, 0, 0, UInt8(d % 32), UInt8(d / 32)] }
  let rmrr = le(1, 2) + le(UInt64(24 + scopes.count), 2) + le(0, 2) + le(0, 2) + le(0x7F00_0000, 8)
    + le(0x7F00_FFFF, 8) + scopes
  var b = Array("DMAR".utf8) + [UInt8](repeating: 0, count: 32) + [38, 1] + [UInt8](repeating: 0, count: 10) + unit + rmrr
  for i in 0..<4 { b[4 + i] = UInt8(truncatingIfNeeded: b.count >> (8 * i)) }
  b[9] = 0 &- b.reduce(0, &+)
  let t = try! Table(b)
  precondition(IOMMUs.units(TableSet([t]), functions: []).count <= 1)
}

/// An RMRR that names 32 or more endpoints a unit covers: its scope length
/// doesn't fit the descriptor's byte, and devmgr must not trap on it. 31 do
/// fit.
@Test func aReservedRangeNaming32EndpointsDoesNotTrap() async {
  await #expect(processExitsWith: .success) { unitsForAReservedRange(naming: 31) }
  await #expect(processExitsWith: .success) { unitsForAReservedRange(naming: 32) }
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

/// A power resource two devices share is cut only when neither wants it.
@Test func aSharedPowerResourceIsCutByItsLastHolder() {
  var use = ResourceUse()
  let steps = [
    use.on(1, for: "\\_SB_.GPU_"), use.on(1, for: "\\_SB_.GPUP"), use.on(1, for: "\\_SB_.GPUP"),  // again: held
    use.off(1, for: "\\_SB_.GPUP"), use.off(1, for: "\\_SB_.GPUP"),  // it no longer holds it
    use.off(1, for: "\\_SB_.GPU_"), use.off(1, for: "\\_SB_.GPU_"),
  ]
  #expect(steps == [true, false, false, false, false, true, false])
}

/// A root bus whose _PRT names pin 255 (there are four, 0 to 3).
private func routesOfABadPin() throws {
  func name(_ s: String, _ value: [UInt8]) -> [UInt8] { [0x08] + Array(s.utf8) + value }
  let hid: [UInt8] = [0x0D] + Array("PNP0A08".utf8) + [0]
  let route: [UInt8] = [0x12, 0x0C, 4, 0x0C, 0xFF, 0xFF, 1, 0, 0x0A, 0xFF, 0x00, 0x0A, 16]
  let body = name("_HID", hid) + name("_PRT", [0x12, 0x0F, 1] + route)
  var b = Array("DSDT".utf8) + [UInt8](repeating: 0, count: 32)
  b += [0x5B, 0x82, UInt8(1 + 4 + body.count)] + Array("PCI0".utf8) + body
  b[8] = 2
  for i in 0..<4 { b[4 + i] = UInt8(truncatingIfNeeded: b.count >> (8 * i)) }
  b[9] = 0 &- b.reduce(0, &+)
  let host = MachineHost<RecordingConfig>(readMemory: { _, _ in nil }, writeMemory: { _, _, _ in false }, readPort: nil,
                                          writePort: nil, config: nil)
  var ns = Namespace(integerBits: 64)
  try ns.load(try Table(b), host: host)
  let routes = try ns.interruptRoutes(host: host)
  precondition(routes.isEmpty)
}

@Test func aRoutingPinThatIsNoPinIsSkipped() async {
  await #expect(processExitsWith: .success) { try! routesOfABadPin() }
}

/// A second range inside held pages is not granted the first's handle, and
/// the first's again is.
@Test func theFirstRangesHandleIsGivenForItself() {
  var mmios = MMIOGrants(ledger: PageLedger(), host: "h")
  mmios.held.append((0x900_0310, 4, 7))
  #expect(mmios.lookup(0x900_0310, 4) == .same(7))
  #expect(mmios.lookup(0x900_0400, 4) == .window(7))
  #expect(mmios.lookup(0x900_1000, 4) == .none)
}

/// A unit that refuses a claim gives the device no BTI: the stub stands in
/// only for a unit that doesn't cover it.
@Test func aRefusedClaimGetsNoStubBTI() {
  #expect(DMAPath.mayStandIn(refused: nil))
  #expect(DMAPath.mayStandIn(refused: .outOfRange))
  #expect(!DMAPath.mayStandIn(refused: .alreadyBound))
  #expect(!DMAPath.mayStandIn(refused: .noResources))
  #expect(DMAPath.untranslated(DMAPath.passthrough.note) && DMAPath.untranslated(DMAPath.ownMMU.note))
  #expect(!DMAPath.untranslated("intel@0xfed90000"))
}

/// The copy of a host's untranslated BTI is released only once its instance
/// is gone, and only that instance's.
@Test func aKeptBTIIsReleasedOnlyAfterItsInstance() {
  var kept = KeptBTIs()
  let first = kept.begin("h")
  kept.keep("h", 7)
  kept.keep("other", 9)
  let none = kept.drain("h")
  let again = kept.begin("h")
  kept.keep("h", 8)
  #expect(!first && again)
  #expect(none == [])
  let gone = kept.drain("h")
  #expect(gone == [7])
  let after = kept.drain("h")
  #expect(after == [])
}

/// A host driver's `pci` names only what the host's node has: its reg
/// (function pages, MSI registers), ranges (windows) and interrupts.
@Test func aHostedBusOutsideItsHostsNodeIsRefused() {
  let claims = HostNodeClaims(
    reg: [(0xca80_0000, 0x1000), (0x9f00_0000, 0x2000)], interrupts: [141],
    properties: "linux,pci-domain <0x0>\nranges <0x02000000 0x0 0x90000000 0x0 0x90000000 0x0 0x0f000000>\n")
  func bus(_ text: String) -> HostedBus { HostedBus(text: text) }
  let good = "memory 0x90000000 0x9effffff\nmsi dwc 0xca800820 0x1000 141\nfunction 01:00.0 0x9f000000\n"
  #expect(claims.refusal(of: bus(good)) == nil)
  #expect(claims.refusal(of: bus("function 01:00.0 0x80000000\n")) != nil)
  #expect(claims.refusal(of: bus("memory 0x90000000 0x9fffffff\n")) != nil)
  #expect(claims.refusal(of: bus("msi dwc 0x80000000 0x1000 141\n")) != nil)
  #expect(claims.refusal(of: bus("msi dwc 0xca800820 0x1000 7\n")) != nil)
  // A window that translates isn't one the CPU reaches at the bus's address.
  let shifted = HostNodeClaims(reg: [], interrupts: [], properties: "ranges <0x02000000 0x0 0x0 0x0 0x90000000 0x0 0x1000>\n")
  #expect(shifted.refusal(of: bus("memory 0x0 0xfff\n")) != nil)
}

/// The K1's pcie1 node (k1.dtsi) as the tree bus gives it, and the bus
/// k1-pcie serves for it: it must be taken.
@Test func theK1sOwnPCIeHostIsNotRefused() {
  let claims = HostNodeClaims(
    reg: [(0xca40_0000, 0x1000), (0xca70_0000, 0x1_ff24), (0x9f00_0000, 0x2000), (0xc0c2_0000, 0x1000)],
    interrupts: [142],
    properties: "linux,pci-domain <0x1>\n#address-cells <0x3>\n#size-cells <0x2>\n"
      + "ranges <0x1000000 0x0 0x0 0x0 0x9f002000 0x0 0x100000 0x2000000 0x0 0x90000000 0x0 0x90000000 0x0 0xf000000>\n"
      + "pcie@0/ranges\n")
  let bus = HostedBus(text: "segment 1\nmemory 0x90000000 0x9effffff\ndma-bits 31\n"
    + "msi dwc 0xca400820 0x1000 142\nfunction 01:00.0 0x9f000000\n")
  #expect(claims.refusal(of: bus) == nil)
}
