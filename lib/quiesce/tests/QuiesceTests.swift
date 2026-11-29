// SPDX-License-Identifier: BSD-3-Clause

// The panic quiesce list (D196): what a registration may ask, the bounds a
// panic's replay stays inside, and what a set's replacement and removal leave.

import Quiesce
import Testing

/// A machine of registers: one resource granting [base, base + size), pages
/// that map to a table of words, a clock that advances with each read.
private final class Machine {
  var granted: Range<UInt64>
  var words: [UInt64: UInt64] = [:]  // physical address of a register -> its value
  var log: [String] = []
  var mapped: [UInt: UInt64] = [:]  // virtual page -> physical page
  var nextVirtual: UInt = 0x10_0000
  var maps = 0
  var ns: UInt64 = 0
  var mapFails = false
  /// A register that reads as this after `reads` reads of it, to model a status that settles.
  var settles: [UInt64: (reads: Int, value: UInt64)] = [:]
  var readCount: [UInt64: Int] = [:]
  init(granted: Range<UInt64>) { self.granted = granted }

  func physical(_ virtual: UInt) -> UInt64 {
    let page = virtual & ~UInt(4095)
    return mapped[page]! + UInt64(virtual - page)
  }
}

private struct World: QuiesceWorld {
  let m: Machine
  func grants(_ address: UInt64, _ size: UInt64) -> Bool { m.granted.contains(address) && m.granted.contains(address + size - 1) }
  mutating func map(page: UInt64) -> UInt? {
    if m.mapFails { return nil }
    let v = m.nextVirtual
    m.nextVirtual += 0x1000
    m.mapped[v] = page
    m.maps += 1
    return v
  }
  mutating func unmap(_ virtual: UInt) { m.mapped[virtual] = nil }
  func load(_ virtual: UInt, width: Int) -> UInt64 {
    let p = m.physical(virtual)
    m.readCount[p, default: 0] += 1
    m.ns += 1000
    if let s = m.settles[p], m.readCount[p]! > s.reads { return s.value }
    return m.words[p] ?? 0
  }
  func store(_ virtual: UInt, width: Int, _ value: UInt64) {
    let p = m.physical(virtual)
    m.log.append("w\(width) \(String(p, radix: 16)) \(String(value, radix: 16))")
    m.words[p] = value
  }
  func now() -> UInt64 {
    m.ns += 100
    return m.ns
  }
  func barrier() {}
}

private struct Fixture: ~Copyable {
  let storage: UnsafeMutableRawPointer
  var list: QuiesceList
  let machine = Machine(granted: 0x3000_0000..<0x3010_0000)
  var world: World
  init() {
    storage = UnsafeMutableRawPointer.allocate(byteCount: QuiesceList.bytes, alignment: 16)
    storage.initializeMemory(as: UInt8.self, repeating: 0, count: QuiesceList.bytes)
    list = unsafe QuiesceList(storage: storage)
    world = World(m: machine)
  }
  deinit { storage.deallocate() }

  mutating func set(_ key: UInt32, _ ops: [QuiesceOp]) throws(QuiesceError) {
    try list.set(key: key, ops: ops.span, world: &world)
  }
}

private let base: UInt64 = 0x3000_0000

private func write(_ address: UInt64, width: UInt8 = 4, _ value: UInt64) -> QuiesceOp {
  QuiesceOp(kind: 1, width: width, address: address, value: value)
}
private func update(_ address: UInt64, width: UInt8 = 2, mask: UInt64, _ value: UInt64) -> QuiesceOp {
  QuiesceOp(kind: 2, width: width, address: address, mask: mask, value: value)
}
private func poll(_ address: UInt64, mask: UInt64, _ value: UInt64, micros: UInt32 = 100) -> QuiesceOp {
  QuiesceOp(kind: 3, width: 4, timeoutMicros: micros, address: address, mask: mask, value: value)
}

@Test func theOpIs32Bytes() {
  #expect(MemoryLayout<QuiesceOp>.size == 32)
  #expect(MemoryLayout<QuiesceOp>.alignment == 8)
  #expect(MemoryLayout<QuiesceOp>.offset(of: \.address) == 8)
  #expect(MemoryLayout<QuiesceOp>.offset(of: \.mask) == 16)
  #expect(MemoryLayout<QuiesceOp>.offset(of: \.value) == 24)
}

@Test func anAcceptedSetIsReplayedInOrder() throws {
  var f = Fixture()
  f.machine.words[base + 0x104] = 0x0107  // a PCI command register with bus master on
  try f.set(1, [update(base + 0x104, mask: 4, 0), write(base + 0x200, 0xdead), poll(base + 0x300, mask: 1, 1)])
  f.machine.words[base + 0x300] = 1
  let report = f.list.replay(world: f.world)
  #expect(report.sets == 1 && report.writes == 2 && report.polls == 1 && report.timedOut == 0)
  #expect(f.machine.words[base + 0x104] == 0x0103)  // only bit 2 changed
  #expect(f.machine.log == ["w2 30000104 103", "w4 30000200 dead"])
}

@Test func aPollThatTimesOutIsCountedAndTheReplayGoesOn() throws {
  var f = Fixture()
  try f.set(1, [poll(base + 0x300, mask: 1, 1, micros: 50)])
  try f.set(2, [write(base + 0x400, 7)])
  let report = f.list.replay(world: f.world)
  #expect(report.polls == 1 && report.timedOut == 1 && report.writes == 1)
  #expect(f.machine.words[base + 0x400] == 7)
  // It waited about its timeout and no longer (the model's clock moves 1.1 us a read).
  #expect(f.machine.ns < 200_000)
}

@Test func aPollThatSettlesEnds() throws {
  var f = Fixture()
  try f.set(1, [write(base, 1), poll(base + 0x300, mask: 0xf, 2, micros: 500)])
  f.machine.settles[base + 0x300] = (reads: 5, value: 2)
  let report = f.list.replay(world: f.world)
  #expect(report.timedOut == 0 && report.polls == 1)
}

@Test func refusesWhatTheResourceDoesNotGrant() throws {
  var f = Fixture()
  #expect(throws: QuiesceError.notGranted) { try f.set(1, [write(base + 0x10_0000, 0)]) }
  #expect(throws: QuiesceError.notGranted) { try f.set(1, [write(base - 4, 0)]) }
  // Nothing of the refused set was kept, nor mapped.
  #expect(f.list.counts == (0, 0))
  #expect(f.machine.maps == 0)
}

@Test func refusesMalformedOperations() throws {
  var f = Fixture()
  #expect(throws: QuiesceError.badOp) { try f.set(1, [QuiesceOp(kind: 0, width: 4, address: base, value: 0)]) }
  #expect(throws: QuiesceError.badOp) { try f.set(1, [QuiesceOp(kind: 4, width: 4, address: base, value: 0)]) }
  #expect(throws: QuiesceError.badOp) { try f.set(1, [QuiesceOp(kind: 1, width: 4, reserved: 1, address: base, value: 0)]) }
  #expect(throws: QuiesceError.badAccess) { try f.set(1, [write(base, width: 3, 0)]) }
  #expect(throws: QuiesceError.badAccess) { try f.set(1, [write(base, width: 0, 0)]) }
  #expect(throws: QuiesceError.badAccess) { try f.set(1, [write(base + 2, width: 4, 0)]) }  // misaligned
  #expect(throws: QuiesceError.badAccess) { try f.set(1, [write(base + 4, width: 8, 0)]) }
  #expect(throws: QuiesceError.badValue) { try f.set(1, [write(base, width: 1, 0x100)]) }  // wider than the access
  #expect(throws: QuiesceError.badValue) { try f.set(1, [write(base, width: 4, 0x1_0000_0000)]) }
  #expect(throws: QuiesceError.badValue) { try f.set(1, [QuiesceOp(kind: 1, width: 4, address: base, mask: 1, value: 0)]) }
  #expect(throws: QuiesceError.badValue) { try f.set(1, [update(base, mask: 0, 0)]) }  // changes nothing
  #expect(throws: QuiesceError.badValue) { try f.set(1, [update(base, mask: 4, 8)]) }  // value outside the mask
  #expect(throws: QuiesceError.badValue) { try f.set(1, [QuiesceOp(kind: 1, width: 4, timeoutMicros: 5, address: base, value: 0)]) }
  #expect(throws: QuiesceError.badValue) { try f.set(1, [poll(base, mask: 1, 1, micros: 0)]) }
  #expect(throws: QuiesceError.badValue) { try f.set(1, [poll(base, mask: 1, 1, micros: 1001)]) }
  #expect(throws: QuiesceError.badValue) { try f.set(1, [poll(base, mask: 0, 0)]) }
  #expect(f.list.counts == (0, 0))
}

@Test func anAccessStaysInOnePage() throws {
  var f = Fixture()
  try f.set(1, [write(base + 0xFFC, width: 4, 0), write(base + 0xFF8, width: 8, 0)])
  #expect(throws: QuiesceError.badAccess) { try f.set(2, [write(base + 0xFFC, width: 8, 0)]) }
}

@Test func aSetHoldsAtMostEightOperations() throws {
  var f = Fixture()
  try f.set(1, (0..<8).map { write(base + UInt64($0 * 4), 0) })
  #expect(throws: QuiesceError.tooManyOps) { try f.set(1, (0..<9).map { write(base + UInt64($0 * 4), 0) }) }
  // The refused replacement left the old set.
  #expect(f.list.counts == (1, 8))
}

@Test func theListHoldsAtMost128Sets() throws {
  var f = Fixture()
  for key in 0..<128 { try f.set(UInt32(key), [write(base + UInt64(key * 4), 1)]) }
  #expect(f.list.counts == (128, 128))
  #expect(throws: QuiesceError.full) { try f.set(500, [write(base, 1)]) }
  // A set already there may be replaced (made beside the old one), and removed.
  try f.set(7, [write(base + 0x800, 2), write(base + 0x804, 3)])
  #expect(f.list.counts == (128, 129))
  try f.set(7, [])
  #expect(f.list.counts == (127, 127))
  try f.set(500, [write(base, 1)])
  #expect(f.list.counts == (128, 128))
  let report = f.list.replay(world: f.world)
  #expect(report.sets == 128 && report.writes == 128)
}

@Test func theWaitsTogetherAreBounded() throws {
  var f = Fixture()
  for key in 0..<20 { try f.set(UInt32(key), [poll(base + UInt64(key * 4), mask: 1, 1, micros: 1000)]) }  // 20 ms
  #expect(throws: QuiesceError.pollBudget) { try f.set(99, [poll(base, mask: 1, 1, micros: 1)]) }
  // Replacing one of them counts what it had out.
  try f.set(3, [poll(base + 12, mask: 1, 1, micros: 1000)])
  #expect(throws: QuiesceError.pollBudget) { try f.set(3, [poll(base + 12, mask: 1, 1, micros: 1000), poll(base + 16, mask: 1, 1, micros: 1)]) }
  try f.set(3, [])
  try f.set(99, [poll(base, mask: 1, 1, micros: 1000)])
  // A replay of 20 polls that all time out takes about 20 ms of the clock, not more.
  let report = f.list.replay(world: f.world)
  #expect(report.timedOut == 20)
  #expect(f.machine.ns < 20_000_000 + 20 * 5_000)
}

@Test func aReplacementReplacesAndRemovalUnmaps() throws {
  var f = Fixture()
  try f.set(1, [write(base + 0x10, 1)])
  try f.set(1, [write(base + 0x20, 2)])
  #expect(f.list.counts == (1, 1))
  #expect(f.machine.mapped.count == 1)  // the old page is unmapped
  _ = f.list.replay(world: f.world)
  #expect(f.machine.log == ["w4 30000020 2"])
  try f.set(1, [])
  #expect(f.list.counts == (0, 0))
  #expect(f.machine.mapped.isEmpty)
  try f.set(1, [])  // removing what isn't there is nothing
  f.machine.log = []
  let report = f.list.replay(world: f.world)
  #expect(report == QuiesceReport() && f.machine.log.isEmpty)
}

@Test func aRefusedReplacementKeepsTheOldSet() throws {
  var f = Fixture()
  try f.set(1, [write(base + 0x10, 1)])
  #expect(throws: QuiesceError.notGranted) { try f.set(1, [write(base + 0x10, 5), write(base + 0x20_0000, 0)]) }
  f.machine.mapFails = true
  #expect(throws: QuiesceError.noMapping) { try f.set(1, [write(base + 0x10, 5)]) }
  f.machine.mapFails = false
  _ = f.list.replay(world: f.world)
  #expect(f.machine.log == ["w4 30000010 1"])
  #expect(f.machine.mapped.count == 1)
}

@Test func aFailedMappingMidSetUnmapsTheRest() throws {
  var f = Fixture()
  // Two pages: the second map fails.
  f.machine.mapFails = false
  try f.set(1, [write(base, 1)])
  let before = f.machine.mapped.count
  f.machine.mapFails = true
  #expect(throws: QuiesceError.noMapping) { try f.set(2, [write(base + 0x1000, 1), write(base + 0x2000, 1)]) }
  #expect(f.machine.mapped.count == before)
}

@Test func operationsOfOneSetShareNoStateWithAnother() throws {
  var f = Fixture()
  try f.set(1, [write(base + 0x10, 1)])
  try f.set(2, [write(base + 0x10, 2)])
  _ = f.list.replay(world: f.world)
  // Slot order, which is the order they were made while none was removed.
  #expect(f.machine.log == ["w4 30000010 1", "w4 30000010 2"])
}

@Test func theStoreFitsInItsBytes() {
  #expect(QuiesceList.bytes == 129 * MemoryLayout<QuiesceSet>.stride)
  #expect(QuiesceList.bytes < 64 * 1024)
}
