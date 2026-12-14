// SPDX-License-Identifier: BSD-3-Clause

// Checks from the graphics component review, batch 1 (the native Mali path).
// Each checks state, never timing.

import Mali
@testable import MaliService
import PageTables
import Testing

private let stream: UInt64 = 0x10000

private struct ReviewRig {
  var s = Service(backend: FakeDevice())
  var c = 0
  var vm: UInt32 = 0
  var buffer: UInt32 = 0
  var group: UInt32 = 0
  var sync: UInt32 = 0
  var gate: UInt32 = 0

  init() throws {
    c = s.openContext()
    vm = try s.createVM(c, userRange: 0).id
    buffer = try s.createBuffer(c, size: 8192, flags: 0).id
    try s.bind(c, vm: vm, buffer: buffer, offset: 0, size: 8192, address: stream, flags: 0)
    group = try s.createGroup(c, vm: vm, queues: [(4096, 0)], priority: 1)
    sync = try s.addSync(c, counter: 100)
    gate = try s.addSync(c, counter: 200)
  }

  mutating func job(waits: [CSFSync] = [], signals: [CSFSync] = []) throws {
    try s.submit(c, group: group, jobs: [CSFJob(queue: 0, stream: stream, size: 64, flush: 0)], waits: waits,
                 signals: signals)
  }

  mutating func drive(_ steps: Int = 30) {
    for _ in 0..<steps {
      s.scheduler.link.step()
      s.pump()
    }
  }

  /// The firmware stops answering and the full reset fails.
  mutating func loseDevice() {
    s.scheduler.link.link.resetOK = false
    s.scheduler.link.link.events.append(.pingTimeout)
    s.pump()
  }
}

@Test func reviewACounterValuePastInt64IsRefusedAndHeld() throws {
  #expect(CSFCounterValue.delta(now: 0, to: 1 << 63) == Int64.max)
  #expect(CSFCounterValue.delta(now: 5, to: UInt64.max) == Int64.max - 5)
  #expect(CSFCounterValue.delta(now: 5, to: 5) == nil)
  var r = try ReviewRig()
  #expect(throws: CSFServiceError.invalid) { try r.job(signals: [CSFSync(id: r.sync, value: 1 << 63)]) }
  #expect(throws: CSFServiceError.invalid) { try r.job(waits: [CSFSync(id: r.gate, value: 1 << 63)]) }
  #expect(r.s.pending.isEmpty && r.s.submitted.isEmpty)
}

@Test func reviewVMRecordsDoNotGrowWithEveryVMEverMade() throws {
  var s = Service(backend: FakeDevice())
  let c = s.openContext()
  for _ in 0..<500 {
    let vm = try s.createVM(c, userRange: 0).id
    try s.destroyVM(c, vm)
  }
  #expect(s.vms.count <= Service.maxVMs, "VM records: \(s.vms.count)")
}

@Test func reviewSubmissionsWaitingOnACounterAreBounded() throws {
  var r = try ReviewRig()
  var refused = false
  for _ in 0..<3000 {
    do { try r.job(waits: [CSFSync(id: r.gate, value: 1)]) } catch {
      refused = true
      break
    }
  }
  #expect(refused, "waiting submissions accepted: \(r.s.pending.count)")
}

@Test func reviewTilerHeapsAndGroupsCountAgainstTheContextsBytes() throws {
  var s = Service(backend: FakeDevice())
  let c = s.openContext()
  for _ in 0..<6 {
    let vm = try s.createVM(c, userRange: 0).id
    _ = try? s.createHeap(c, vm: vm, initialChunks: 128, chunkSize: 8 << 20, maxChunks: 255, targetInFlight: 1)
  }
  let total = s.scheduler.link.buffers.values.reduce(0, +)
  #expect(total <= Service.maxContextBytes, "driver memory held for one context: \(total >> 20) MiB")
  #expect(s.contexts[c]!.bytes == total)

  var r = try ReviewRig()
  // The buffer's 8 KiB, the sync page, the ring and its control area.
  #expect(r.s.contexts[r.c]!.bytes == 8192 + 4096 + 4096 + 8192)
  try r.s.destroyGroup(r.c, r.group)
  r.drive()
  #expect(r.s.contexts[r.c]!.bytes == 8192)
  r.s.contexts[r.c]!.bytes = Service.maxContextBytes - 4096
  #expect(throws: CSFServiceError.unavailable) {
    _ = try r.s.createGroup(r.c, vm: r.vm, queues: [(4096, 0)], priority: 1)
  }
}

@Test func reviewOpenContextsAreLimited() throws {
  var s = Service(backend: FakeDevice())
  for _ in 0..<Service.maxContextsPerConnection { _ = try s.open(connection: 1) }
  #expect(throws: CSFServiceError.unavailable) { _ = try s.open(connection: 1) }
  var connection = 2
  var open = Service.maxContextsPerConnection
  while open < Service.maxContexts {
    _ = try s.open(connection: connection)
    connection += 1
    open += 1
  }
  #expect(throws: CSFServiceError.unavailable) { _ = try s.open(connection: connection) }
  s.closeContext(0)
  _ = try s.open(connection: 1)
}

@Test func reviewALostDeviceEndsTheHostAndFreesNothing() throws {
  var r = try ReviewRig()
  r.s.scheduler.link.link.queues[FakeLink.key(0, 0)] = FakeLink.Queue(hang: true)
  try r.job(signals: [CSFSync(id: r.sync, value: 1)])
  try r.job(waits: [CSFSync(id: r.gate, value: 1)], signals: [CSFSync(id: r.sync, value: 2)])
  r.loseDevice()
  #expect(r.s.scheduler.deviceLost)
  #expect(r.s.scheduler.link.losses == 1)
  // Whoever waits is let go.
  #expect(r.s.scheduler.link.counters[100] == 2)
  r.s.pump()
  #expect(r.s.scheduler.link.losses == 1)
  // The reset failed, so nothing has stopped the GPU.
  r.s.closeContext(r.c)
  #expect(r.s.scheduler.link.freedBuffers.isEmpty, "freed: \(r.s.scheduler.link.freedBuffers)")
  #expect(r.s.scheduler.link.detached.isEmpty && r.s.scheduler.link.vmsDestroyed.isEmpty)
}

@Test func reviewMemoryInDoubtWaitsForAReset() {
  var list = RetireList<Int>()
  let now = list.mayFree(1)
  list.doubt()
  let second = list.mayFree(2)
  let third = list.mayFree(3)
  #expect(now && !second && !third)
  #expect(list.drain() == [2, 3])
  let after = list.mayFree(4)
  #expect(after && list.held.isEmpty)
}

@Test func reviewAnUnmapThatFailsKeepsTheBuffer() throws {
  var r = try ReviewRig()
  try r.s.destroyGroup(r.c, r.group)
  r.drive()
  r.s.scheduler.link.failUnmap = true
  #expect(throws: CSFServiceError.noMemory) { try r.s.unbind(r.c, vm: r.vm, address: stream, size: 4096) }
  #expect(throws: CSFServiceError.noMemory) {
    try r.s.bind(r.c, vm: r.vm, buffer: r.buffer, offset: 0, size: 4096, address: stream, flags: 0)
  }
  let key = r.s.contexts[r.c]!.buffers[0].key
  try r.s.destroyBuffer(r.c, r.buffer)
  #expect(!r.s.scheduler.link.freedBuffers.contains(key), "freed while still mapped")
  // The tables go with the VM, and then the buffer.
  try r.s.destroyVM(r.c, r.vm)
  #expect(r.s.scheduler.link.vmsDestroyed.count == 1 && r.s.scheduler.link.freedBuffers.contains(key))
}

@Test func reviewAClosedContextsStillMappedBufferGoesWithItsVM() throws {
  var r = try ReviewRig()
  r.s.scheduler.link.link.queues[FakeLink.key(0, 0)] = FakeLink.Queue(hang: true)
  try r.job()
  let key = r.s.contexts[r.c]!.buffers[0].key
  r.s.scheduler.link.failUnmap = true
  r.s.closeContext(r.c)
  if r.s.scheduler.link.vmsDestroyed.isEmpty { #expect(!r.s.scheduler.link.freedBuffers.contains(key)) }
  r.drive()
  #expect(r.s.scheduler.link.vmsDestroyed.count == 1 && r.s.scheduler.link.freedBuffers.contains(key))
}

@Test func reviewAnEndedGroupsWaitingSubmissionsRaiseTheirSignals() throws {
  var r = try ReviewRig()
  try r.job()
  r.drive()
  try r.job(waits: [CSFSync(id: r.gate, value: 1)], signals: [CSFSync(id: r.sync, value: 1)])
  let csg = try #require(r.s.scheduler.info(0)?.csg)
  r.s.scheduler.link.link.events.append(.csFatal(csg: csg, queue: 0, unrecoverable: false))
  r.drive()
  #expect(r.s.isLost(r.c))
  #expect(r.s.scheduler.link.counters[100] == 1, "signal not raised; still pending: \(r.s.pending.count)")
}

@Test func reviewADestroyedGroupsSubmissionsRaiseTheirSignals() throws {
  var r = try ReviewRig()
  r.s.scheduler.link.link.queues[FakeLink.key(0, 0)] = FakeLink.Queue(hang: true)
  try r.job(signals: [CSFSync(id: r.sync, value: 1)])
  try r.job(waits: [CSFSync(id: r.gate, value: 1)], signals: [CSFSync(id: r.sync, value: 2)])
  try r.s.destroyGroup(r.c, r.group)
  r.drive()
  #expect(r.s.scheduler.link.counters[100] == 2)
  #expect(r.s.pending.isEmpty && r.s.submitted.isEmpty)
}

@Test func reviewAClosedContextsSubmissionsRaiseTheirSignals() throws {
  var r = try ReviewRig()
  r.s.scheduler.link.link.queues[FakeLink.key(0, 0)] = FakeLink.Queue(hang: true)
  try r.job(signals: [CSFSync(id: r.sync, value: 1)])
  r.s.closeContext(r.c)
  #expect(r.s.scheduler.link.counters[100] == 1)
}

@Test func reviewAHungJobsTimeoutIsScheduled() throws {
  var r = try ReviewRig()
  r.s.scheduler.link.link.queues[FakeLink.key(0, 0)] = FakeLink.Queue(hang: true)
  try r.job()
  r.s.pump()
  r.s.pump()
  // The job has 5 s; with no interrupt coming, the service must ask to be woken.
  let limit = r.s.scheduler.link.clock + 5_100_000_000
  let wake = r.s.nextWake
  #expect(wake != nil && wake! <= limit, "nextWake: \(String(describing: wake))")
}

@Test func reviewAWaitOnACounterIsPolledLessAndLessOftenAndWakesTheSleeper() throws {
  var r = try ReviewRig()
  // A sleeper that has nothing to do sleeps to the watchdog.
  #expect(r.s.plan(latest: 12_000_000_000) == 12_000_000_000)
  try r.job(waits: [CSFSync(id: r.gate, value: 1)])
  let first = r.s.takeKick()
  let second = r.s.takeKick()
  #expect(first && !second)
  #expect(r.s.nextWake == r.s.scheduler.link.clock + Service.pollFirst)
  for _ in 0..<20 {
    r.s.scheduler.link.clock = r.s.nextWake!
    r.s.pump()
  }
  #expect(r.s.nextWake == r.s.scheduler.link.clock + Service.pollMost)
  // A pump before its time leaves it.
  r.s.pump()
  #expect(r.s.nextWake == r.s.scheduler.link.clock + Service.pollMost)
}

@Test func reviewABindKeepsItsBindingsBounded() throws {
  var s = Service(backend: FakeDevice())
  let c = s.openContext()
  let vm = try s.createVM(c, userRange: 0).id
  let window = Service.dummySize
  #expect(throws: CSFServiceError.unavailable) {
    try s.bind(c, vm: vm, buffer: 0, offset: 0, size: window * UInt64(Service.maxBindings + 1), address: window,
               flags: CSFBindFlags.sparse)
  }
  #expect(throws: CSFServiceError.invalid) {
    _ = try s.createHeap(c, vm: vm, initialChunks: Service.maxInitialChunks + 1, chunkSize: 128 << 10,
                         maxChunks: 1000, targetInFlight: 1)
  }
}

@Test func reviewA2MiBBindWorksWhereSmallPagesWereBound() throws {
  var tables = try GPUTables(memory: HostPages())
  let a = MapAttributes(writable: true, cache: .writeCombining)
  try tables.map(virt: 2 * MiB, phys: 0x8000, size: 0x1000, a)
  try tables.unmap(virt: 2 * MiB, size: 0x1000)
  #expect(throws: Never.self) { try tables.mapOver(virt: 2 * MiB, phys: 4 * MiB, size: 4 * MiB, a) }
  #expect(lookup(GPUPageTable.self, root: tables.rootLow, 2 * MiB + 0x1000) != nil)
  #expect(lookup(GPUPageTable.self, root: tables.rootLow, 6 * MiB - 0x1000) != nil)
  // A page already there is still an overlap.
  #expect(throws: MapError.self) { try tables.mapOver(virt: 2 * MiB, phys: 4 * MiB, size: 2 * MiB, a) }
}
