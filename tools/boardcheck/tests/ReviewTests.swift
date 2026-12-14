// SPDX-License-Identifier: BSD-3-Clause

// Review checks (docs/review.md, drivers/bus): a _PRT whose pin is past
// INTD, as devmgr reads it.

import DevMgr
import TDACPI
import Testing

private final class NoHost: ACPIHost {
  func supportsInterface(_ name: [UInt8]) -> Bool { false }
  func sleep(milliseconds: UInt64) {}
  func stall(microseconds: UInt64) {}
  func notify(_ node: Int, _ value: UInt64) {}
  func timer() -> UInt64 { 0 }
  func debug(_ text: [UInt8]) {}
  func fatal(type: UInt8, code: UInt32, argument: UInt64) {}
}

/// PkgLength for a package under 4 KiB.
private func pkg(_ content: [UInt8]) -> [UInt8] {
  if content.count + 1 < 0x40 { return [UInt8(content.count + 1)] + content }
  let total = content.count + 2
  return [UInt8(0x40 | total & 0x0F), UInt8(total >> 4)] + content
}

@Test func aPRTPinPastINTDDoesNotTrap() async {
  await #expect(processExitsWith: .success) {
    // Device (PCI0) { Name (_HID, "PNP0A08")
    //   Name (_PRT, Package () { Package () { 0x1FFFF, 0xFF, 0, 16 } }) }
    let entry = [0x12] + pkg([4, 0x0C, 0xFF, 0xFF, 0x01, 0x00, 0x0A, 0xFF, 0x00, 0x0A, 16])
    let body = [0x08] + Array("_HID".utf8) + [0x0D] + Array("PNP0A08".utf8) + [0]
      + [0x08] + Array("_PRT".utf8) + [0x12] + pkg([1] + entry)
    let aml: [UInt8] = [0x5B, 0x82] + pkg(Array("PCI0".utf8) + body)
    var table = Array("DSDT".utf8) + [UInt8(36 + aml.count), 0, 0, 0, 2, 0] + [UInt8](repeating: 0x20, count: 26) + aml
    table[9] = 0 &- table.reduce(0, &+)
    var ns = Namespace()
    let host = NoHost()
    try ns.load(try Table(table), host: host)
    _ = try ns.interruptRoutes(host: host)
  }
}

@Test func aPRTSourceNamingNoLinkDeviceIsNoRoute() throws {
  // Name (_PRT, Package () { Package () { 0x1FFFF, 0, NONE, 0 } }), NONE
  // defined nowhere: the entry routes through a link that isn't there, not
  // to GSI 0.
  let entry = [0x12] + pkg([4, 0x0C, 0xFF, 0xFF, 0x01, 0x00, 0x00] + Array("NONE".utf8) + [0x00])
  let body = [0x08] + Array("_HID".utf8) + [0x0D] + Array("PNP0A08".utf8) + [0]
    + [0x08] + Array("_PRT".utf8) + [0x12] + pkg([1] + entry)
  let aml: [UInt8] = [0x5B, 0x82] + pkg(Array("PCI0".utf8) + body)
  var table = Array("DSDT".utf8) + [UInt8(36 + aml.count), 0, 0, 0, 2, 0] + [UInt8](repeating: 0x20, count: 26) + aml
  table[9] = 0 &- table.reduce(0, &+)
  var ns = Namespace()
  let host = NoHost()
  try ns.load(try Table(table), host: host)
  #expect(try ns.interruptRoutes(host: host).isEmpty)
}
