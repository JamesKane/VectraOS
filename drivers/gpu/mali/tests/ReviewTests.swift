// SPDX-License-Identifier: BSD-3-Clause

// Failing checks of the graphics component review, batch 1 (the native Mali
// path). Each checks state, never timing.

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

@Test func reviewTilerHeapsCountAgainstTheContextsBytes() throws {
  var s = Service(backend: FakeDevice())
  let c = s.openContext()
  for _ in 0..<3 {
    let vm = try s.createVM(c, userRange: 0).id
    _ = try? s.createHeap(c, vm: vm, initialChunks: 255, chunkSize: 8 << 20, maxChunks: 255, targetInFlight: 1)
  }
  let total = s.scheduler.link.buffers.values.reduce(0, +)
  #expect(total <= Service.maxContextBytes, "driver memory held for one context: \(total >> 20) MiB")
}

@Test func reviewALostDeviceStillTakesTheDevicesEvents() throws {
  var r = try ReviewRig()
  r.loseDevice()
  #expect(r.s.scheduler.deviceLost)
  // Backend.pollEvents is what clears the raw interrupt status and moves the watchdog's time on: unpolled, the
  // level-triggered lines and a `nextWatchdog` in the past keep the interrupt threads running for good.
  r.s.scheduler.link.link.events.append(.globalIdle)
  r.s.pump()
  #expect(r.s.scheduler.link.link.events.isEmpty, "events left: \(r.s.scheduler.link.link.events)")
}

@Test func reviewALostDeviceKeepsTheMemoryItMayStillReach() throws {
  var r = try ReviewRig()
  r.s.scheduler.link.link.queues[FakeLink.key(0, 0)] = FakeLink.Queue(hang: true)
  try r.job()
  r.loseDevice()
  #expect(r.s.scheduler.deviceLost)
  // The reset failed, so nothing has stopped the GPU.
  r.s.closeContext(r.c)
  #expect(r.s.scheduler.link.freedBuffers.isEmpty, "freed: \(r.s.scheduler.link.freedBuffers)")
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
  try r.job(waits: [CSFSync(id: r.gate, value: 1)], signals: [CSFSync(id: r.sync, value: 1)])
  try r.s.destroyGroup(r.c, r.group)
  r.drive()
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

@Test func reviewA2MiBBindWorksWhereSmallPagesWereBound() throws {
  var tables = try GPUTables(memory: HostPages())
  let a = MapAttributes(writable: true, cache: .writeCombining)
  try tables.map(virt: 2 * MiB, phys: 0x8000, size: 0x1000, a)
  try tables.unmap(virt: 2 * MiB, size: 0x1000)
  #expect(throws: Never.self) { try tables.map(virt: 2 * MiB, phys: 4 * MiB, size: 2 * MiB, a) }
}

@Test func reviewAnUnmapThatCannotSplitStillUnmaps() throws {
  var tables = try GPUTables(memory: HostPages())
  let a = MapAttributes(writable: true, cache: .writeCombining)
  try tables.map(virt: 2 * MiB, phys: 4 * MiB, size: 2 * MiB, a)
  // The VM's table pages are used up (Backend's TableStore limit).
  tables.memory.arena.limit = tables.memory.arena.pages.count
  // As Backend.unmapRange does, the error is dropped; the service then forgets the range and frees the buffer.
  try? tables.unmap(virt: 2 * MiB, size: 0x1000)
  #expect(lookup(GPUPageTable.self, root: tables.rootLow, 2 * MiB) == nil, "the GPU still reaches the page")
}
