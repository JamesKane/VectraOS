// SPDX-License-Identifier: BSD-3-Clause

// What devmgr binds next and the numbers its devices take (Schedule.swift),
// by state: hosts answer when and in the order the test says.

@testable import DevMgr
import Testing

private let ether = NumberFamily(prefix: "net/ether", subpath: "ether", probe: "ether")
private let disk = NumberFamily(prefix: "dev/sdF", subpath: "sd", probe: "sd")

/// Everything that can be taken now.
private func ready(_ p: inout BindPlan) -> [Int] {
  var out: [Int] = []
  while let n = p.take() { out.append(n.id) }
  return out
}

/// The names that can be given now, as `id=prefixN`.
private func names(_ n: inout Numbering) -> [String] {
  n.take().map { "\($0.id)=\($0.family.prefix)\($0.number)" }
}

/// A consumer waits for a slow provider, however long; a host that names no
/// provider doesn't.
@Test func aConsumerWaitsForItsSlowProvider() {
  var p = BindPlan()
  p.add(waits: [])
  p.add(waits: [0])
  p.add(waits: [])
  #expect(ready(&p) == [0, 2])
  #expect(p.waiting(1) == 0 && p.held(1))
  p.end(2, ok: true)
  #expect(ready(&p) == [])
  p.end(0, ok: true)
  let next = p.take()
  #expect(next?.id == 1 && next?.failed == [])
  p.end(1, ok: true)
  #expect(p.ended && p.unanswered == 0)
}

/// A consumer of two providers waits for both, and is told which failed.
@Test func aConsumerIsStartedWithoutAProviderThatFailed() {
  var p = BindPlan()
  p.add(waits: [])
  p.add(waits: [])
  p.add(waits: [0, 1])
  #expect(ready(&p) == [0, 1])
  p.end(1, ok: false)
  #expect(p.take() == nil && p.waiting(2) == 0)
  p.end(0, ok: true)
  let next = p.take()
  #expect(next?.id == 2 && next?.failed == [1])
}

/// A cycle's first host doesn't wait for those after it, and the first word
/// about a host stands.
@Test func aCyclesFirstHostDoesNotWait() {
  var p = BindPlan()
  p.add(waits: [1])
  p.add(waits: [0])
  #expect(ready(&p) == [0])
  let first = p.end(0, ok: false)
  let second = p.end(0, ok: true)
  #expect(first && !second && p.outcome(0) == false)
  #expect(ready(&p) == [1])
}

/// A silent host that no one names holds up no other host, and no name of
/// another kind.
@Test func aSilentUnrelatedHostHoldsUpNothing() {
  var p = BindPlan()
  var n = Numbering()
  p.add(waits: [])  // silent
  p.add(waits: [])
  p.add(waits: [1])
  n.add(0, [ether])
  n.add(1, [])
  n.add(2, [disk])
  #expect(ready(&p) == [0, 1])
  p.end(1, ok: true)
  n.answered(1, serves: [])
  #expect(ready(&p) == [2])
  p.end(2, ok: true)
  n.answered(2, serves: [true])
  #expect(names(&n) == ["2=dev/sdF0"])
  #expect(!p.ended && p.outcome(0) == nil)
  #expect(p.unanswered == 1)
}

/// Numbers are given in bind order however the hosts answer. One that fails,
/// or serves none, takes none; a later one of the same kind has no name until
/// those before it have answered.
@Test func numbersFollowBindOrderNotAnswerOrder() {
  var n = Numbering()
  for id in 0..<4 { n.add(id, [ether]) }
  n.answered(3, serves: [true])
  n.answered(1, serves: [false])
  #expect(names(&n) == [])
  n.answered(0, serves: [true])
  #expect(names(&n) == ["0=net/ether0"])
  #expect(names(&n) == [])
  n.answered(2, serves: [])  // failed
  #expect(names(&n) == ["3=net/ether1"])
}

/// A slow PCI host: the others keep their names, and its functions' numbers
/// come after theirs; a later PCI host that answers first waits for it, so its
/// functions' numbers don't move.
@Test func aPCIHostsBusKeepsItsPlace() {
  var n = Numbering()
  n.add(0, [])  // the slow PCI host
  n.add(1, [])  // another
  n.add(2, [ether])
  n.addBus(0)
  n.addBus(1)
  n.answered(1, serves: [])
  n.answered(2, serves: [true])
  #expect(names(&n) == ["2=net/ether0"])
  n.expand(bus: 1, [(id: 3, families: [ether])])
  n.answered(3, serves: [true])
  #expect(names(&n) == [])
  #expect(n.buses == [0])
  n.answered(0, serves: [])
  n.expand(bus: 0, [(id: 4, families: [ether])])
  #expect(names(&n) == [])
  n.answered(4, serves: [true])
  #expect(names(&n) == ["4=net/ether1", "3=net/ether2"])
  #expect(n.buses == [])
}

/// The families a record gives a host: its class's, its sd letter's, and a
/// clock's only where it says `rtc`.
@Test func aRecordSaysWhichNamesItsHostMayTake() throws {
  let i = try DriverIndex(text: """
    driver a
    class usb
    sd U
    match pci-class 0c.03.30
    driver b
    class power
    rtc
    match dt spacemit,p1
    """, file: "t")
  #expect(i.drivers[0].numberFamilies.map { $0.prefix } == ["dev/sdU"])
  #expect(i.drivers[1].numberFamilies.map { $0.prefix } == ["dev/rtc"])
}

/// A host that answered and waits its turn for a number is answered: only the
/// silent one before it is counted, and its name comes when that one fails.
@Test func aHostWaitingItsTurnForANumberIsNotUnanswered() {
  var p = BindPlan()
  var n = Numbering()
  p.add(waits: [])  // silent
  p.add(waits: [])
  n.add(0, [ether])
  n.add(1, [ether])
  #expect(ready(&p) == [0, 1])
  p.end(1, ok: true)
  n.answered(1, serves: [true])
  #expect(names(&n) == [])
  #expect(p.unanswered == 1)
  p.end(0, ok: false)
  n.answered(0, serves: [])
  #expect(names(&n) == ["1=net/ether0"])
  #expect(p.unanswered == 0)
}
