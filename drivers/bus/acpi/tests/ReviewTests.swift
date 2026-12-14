// SPDX-License-Identifier: BSD-3-Clause

// Review checks (docs/review.md, drivers/bus): what an aborted method
// leaves behind, what a long-running namespace keeps, and the limits that
// odd AML gets round.

import HostSystem
@testable import TDACPI
import Testing

private func loaded(_ aml: [UInt8], _ host: RecordingHost) throws -> Namespace {
  var ns = Namespace()
  try ns.load(try Table(AML.dsdt(aml)), host: host)
  return ns
}

@Test func anAbortedMethodsMutexIsReleased() throws {
  // HIGH is level 5, LOW level 1. M1 takes HIGH and fails; M2 then takes
  // LOW, which no one stops it doing.
  let aml = AML.ext(0x01, AML.name("HIGH"), [5]) + AML.ext(0x01, AML.name("LOW"), [1])
    + AML.method("M1", AML.ext(0x23, AML.name("HIGH"), [0xFF, 0xFF])
                 + AML.returning(AML.op(0x85, AML.integer(1), AML.integer(0), AML.none)))
    + AML.method("M2", AML.ext(0x23, AML.name("LOW"), [0xFF, 0xFF]) + AML.ext(0x27, AML.name("LOW"))
                 + AML.returning(AML.integer(1)))
  let host = RecordingHost()
  var ns = try loaded(aml, host)
  #expect(throws: ACPIError.divideByZero) { try ns.evaluate(ns.lookup("\\M1")!, host: host) }
  #expect(throws: Never.self) { try ns.evaluate(ns.lookup("\\M2")!, host: host) }
}

@Test func aMethodsNamesDoNotGrowTheNamespace() throws {
  // Method (M) { Name (T, 3) Return (T) }: what a _TMP does. T is gone
  // from the tree after each call (aMethodsObjectsGoWhenItReturns) but its
  // slot isn't, and at 2^20 slots every definition fails.
  let aml = method(AML.nameObject("T", AML.integer(3)) + AML.returning(AML.name("T")))
  let host = RecordingHost()
  var ns = try loaded(aml, host)
  _ = try ns.evaluate(ns.lookup("\\M")!, host: host)
  let after = ns.nodes.count
  for _ in 0..<100 { _ = try ns.evaluate(ns.lookup("\\M")!, host: host) }
  #expect(ns.nodes.count == after, "\(ns.nodes.count - after) nodes kept by 100 calls")
}

@Test func aMethodsBufferFieldsDoNotGrowTheNamespace() throws {
  // CreateByteField in a method, as _DSM, _OSC and many _CRS do.
  let aml = method(AML.store(AML.buffer([0, 0, 0, 0]), AML.local(0))
                   + AML.op(0x8C, AML.local(0), AML.integer(0), AML.name("F"))
                   + AML.returning(AML.name("F")))
  let host = RecordingHost()
  var ns = try loaded(aml, host)
  _ = try ns.evaluate(ns.lookup("\\M")!, host: host)
  let after = ns.nodes.count
  for _ in 0..<100 { _ = try ns.evaluate(ns.lookup("\\M")!, host: host) }
  #expect(ns.nodes.count == after, "\(ns.nodes.count - after) nodes kept by 100 calls")
}

@Test func aNameWhoseValueFailsDoesNotOutliveItsMethod() throws {
  // Name (T, Mod (7, Arg0)) in a method: M (0) fails, and T goes with it,
  // so M (5) then makes its own.
  let aml = method(AML.nameObject("T", AML.op(0x85, AML.integer(7), AML.arg(0), AML.none))
                   + AML.returning(AML.name("T")), args: 1)
  let host = RecordingHost()
  var ns = try loaded(aml, host)
  #expect(throws: ACPIError.divideByZero) { try ns.evaluate(ns.lookup("\\M")!, [.integer(0)], host: host) }
  #expect(ns.lookup("\\M.T") == nil)
  let again = try? ns.evaluate(ns.lookup("\\M")!, [.integer(5)], host: host)
  #expect(again?.integer == 2)
}

@Test func aSlotUsedAgainDoesNotAnswerToItsOldReference() throws {
  // SET keeps a reference to its own X in G; M's Y then takes X's slot.
  let aml = AML.nameObject("G", AML.integer(0))
    + AML.method("SET", AML.nameObject("X", AML.integer(1)) + AML.op(0x9D, AML.op(0x71, AML.name("X")), AML.name("G")))
    + method(AML.nameObject("Y", AML.integer(2)) + AML.returning(AML.op(0x83, AML.name("G"))))
  let host = RecordingHost()
  var ns = try loaded(aml, host)
  _ = try ns.evaluate(ns.lookup("\\SET")!, host: host)
  #expect(throws: ACPIError.uninitialized) { try ns.evaluate(ns.lookup("\\M")!, host: host) }
}

@Test func aNotifyOnAMethodsObjectIsDropped() throws {
  // The host knows a node by its number, which is another's after the call.
  let aml = method(AML.device("D", []) + AML.op(0x86, AML.name("D"), AML.integer(0x80)))
  let host = RecordingHost()
  var ns = try loaded(aml, host)
  _ = try ns.evaluate(ns.lookup("\\M")!, host: host)
  #expect(host.notifications.isEmpty)
}

@Test func aFullNamespaceIsSaidOnce() throws {
  let aml = method(AML.nameObject("T", AML.integer(3)) + AML.returning(AML.name("T")))
  let host = RecordingHost()
  var ns = try loaded(aml, host)
  ns.nodeLimit = ns.nodes.count
  for _ in 0..<2 { #expect(throws: ACPIError.notFound) { try ns.evaluate(ns.lookup("\\M")!, host: host) } }
  #expect(host.full == [ns.nodes.count])
}

@Test(.enabled(if: Corpus.tableFiles("orangepi-6-plus").contains("DSDT"), "no Sky1 tables: vx acpi import"))
func theSky1sThermalAndPowerMethodsKeepNoSlots() throws {
  // What devmgr evaluates again and again: each thermal zone's _TMP (at
  // every read of `thermal`), and _STA, _ON and _OFF.
  var ns = Namespace()
  let host = RecordingHost()
  for f in ["DSDT", "SSDT1", "SSDT2"] {
    if let bytes = Corpus.bytes("orangepi-6-plus", f) { try ns.load(try Table(bytes), host: host) }
  }
  let wanted = ["_TMP", "_STA", "_ON_", "_OFF"]
  let methods = (0..<ns.nodes.count).filter {
    ns.isLive($0) && wanted.contains(String(decoding: ns.nodes[$0].name.bytes, as: UTF8.self))
  }
  #expect(!methods.isEmpty)
  for m in methods { _ = try? ns.evaluate(m, host: host) }
  let after = ns.nodes.count
  for _ in 0..<20 { for m in methods { _ = try? ns.evaluate(m, host: host) } }
  #expect(ns.nodes.count == after, "\(ns.nodes.count - after) slots kept by 20 rounds of \(methods.count) methods")
}

@Test func aByteFieldFarPastItsBufferIsRefused() throws {
  // Byte index 2^61 + 1: times 8 wraps to bit 8.
  let aml = AML.nameObject("B", AML.buffer([0, 0, 0, 0]))
    + method(AML.op(0x8C, AML.name("B"), AML.integer(0x2000_0000_0000_0001), AML.name("F")))
  #expect(throws: ACPIError.outOfBounds) { try run(aml) }
}

@Test func aScopeInAMethodDoesNotResetTheCallLimit() async {
  // Method (M) { Scope (\_SB) { M () } }, called: the code in the Scope
  // runs on a machine of its own, with no frames, depth or steps counted.
  await #expect(processExitsWith: .success) {
    let bytes = AML.dsdt(AML.method("M", AML.scope("\\_SB", AML.name("\\M"))))
    withStack(2 << 20) {
      do {
        var ns = Namespace()
        let host = RecordingHost()
        try ns.load(try Table(bytes), host: host)
        _ = try ns.evaluate(ns.lookup("\\M")!, host: host)
      } catch {}
    }
  }
}

@Test func aPackageNestedByALoopDoesNotOverflowTheStack() async {
  // Local0 = Package (1) {0}; each turn puts Local0 inside a new package.
  // Store copies it, level by level, on the native stack (devmgr's is
  // 256 KiB).
  await #expect(processExitsWith: .success) {
    let one = AML.packageOf([AML.integer(0)])
    let body = AML.store(one, AML.local(0)) + AML.store(AML.integer(0), AML.local(2))
      + AML.whileLoop(AML.op(0x95, AML.local(2), AML.integer(20_000)),
                      AML.store(one, AML.local(1))
                        + AML.store(AML.local(0), AML.op(0x88, AML.local(1), AML.integer(0), AML.none))
                        + AML.store(AML.local(1), AML.local(0)) + AML.op(0x75, AML.local(2)))
    let bytes = AML.dsdt(AML.method("M", body))
    withStack(1 << 20) {
      do {
        var ns = Namespace()
        let host = RecordingHost()
        try ns.load(try Table(bytes), host: host)
        _ = try ns.evaluate(ns.lookup("\\M")!, host: host)
      } catch {}
    }
  }
}

@Test func aReferenceToAReturnedMethodsObjectHasNoPathToTrapOn() async {
  // Method (T) { Name (X, 1); Return (RefOf (X)) }; Debug = T ().
  await #expect(processExitsWith: .success) {
    let aml = AML.method("T", AML.nameObject("X", AML.integer(1)) + AML.returning(AML.op(0x71, AML.name("X"))))
      + method(AML.store(AML.name("T"), AML.debug))
    _ = try? run(aml)
  }
}
