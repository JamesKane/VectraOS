// SPDX-License-Identifier: BSD-3-Clause

// What a platform device's driver reads at /dev/acpi/power (devmgr(8)): `on`
// only where every power resource of its device says so.

import DevMgr
import TDACPI
import Testing

/// The state of `\_SB.DEV`, whose device has `body`, beside `others`.
private func state(_ body: [UInt8], _ others: [UInt8] = []) throws -> String {
  let host = RecordingHost()
  var ns = Namespace()
  let runs = AML.method("_ON", AML.store(AML.integer(1), AML.name("\\RAN"))) + AML.method("_OFF", AML.store(AML.integer(1), AML.name("\\RAN")))
  func resource(_ name: String, _ sta: [UInt8]) -> [UInt8] { AML.powerResource(name, sta + runs) }
  let says = { (v: UInt64) in AML.method("_STA", AML.returning(AML.integer(v))) }
  let aml = AML.nameObject("RAN", AML.integer(0)) + AML.scope("\\_SB",
    resource("PON1", says(1)) + resource("PON2", says(1)) + resource("POFF", says(0))
      + resource("PBAD", AML.method("_STA", AML.returning(AML.name("\\_SB.NONE")))) + resource("PNOS", [])
      + resource("PSTR", AML.method("_STA", AML.returning(AML.string("on")))) + others + AML.device("DEV", body))
  try ns.load(try Table(AML.dsdt(aml)), host: host)
  let text = devicePowerState(&ns, ns.lookup("\\_SB.DEV")!, host: host)
  // Asking turns nothing on or off.
  #expect(try ns.evaluate(ns.lookup("\\RAN")!, host: host).integer == 0)
  return text
}

private func needs(_ names: String...) -> [UInt8] {
  AML.nameObject("_PR0", AML.packageOf(names.map { AML.name("\\_SB." + $0) }))
}

@Test func aDevicesPowerIsOnOnlyWhereAllItsResourcesSayOn() throws {
  #expect(try state(needs("PON1")) == "on")
  #expect(try state(needs("PON1", "PON2")) == "on")
  #expect(try state(needs("PON1", "POFF")) == "off")
  #expect(try state(needs("POFF")) == "off")
  // None, one with no _STA, one that fails or gives no number: nothing says it is on.
  #expect(try state([]) == "unknown")
  #expect(try state(AML.nameObject("_PR0", AML.packageOf([]))) == "unknown")
  for r in ["PNOS", "PBAD", "PSTR"] {
    #expect(try state(needs(r)) == "unknown", "\(r)")
    #expect(try state(needs("PON1", r)) == "unknown", "\(r) after one that is on")
    #expect(try state(needs(r, "POFF")) == "off", "\(r) before one that is off")
  }
  // A name that is no power resource's.
  #expect(try state(needs("PON1", "SUP"), AML.device("SUP", [])) == "unknown")
}

@Test func aDevicesPowerTakesInItsSupplys() throws {
  let dsd = AML.nameObject("_DSD", AML.packageOf([
    AML.buffer(Namespace.devicePropertiesUUID),
    AML.packageOf([AML.packageOf([AML.string("power-supply"), AML.name("\\_SB.SUP")])]),
  ]))
  #expect(try state(dsd, AML.device("SUP", needs("PON1"))) == "on")
  #expect(try state(dsd, AML.device("SUP", needs("POFF"))) == "off")
  #expect(try state(needs("PON1") + dsd, AML.device("SUP", needs("POFF"))) == "off")
  #expect(try state(dsd, AML.device("SUP", [])) == "unknown")
}
