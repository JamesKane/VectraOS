// SPDX-License-Identifier: BSD-3-Clause

// The component review's checks of the Mali backend (docs/review.md): each fails on the code as reviewed.

import GPUCore
import MaliFakeTransport
import Testing

@testable import GPUCoreMali

private enum Probe: Error { case none }

/// The fake transport, whose next buffer or bind can be made to fail once.
private final class FailingTransport: MaliTransport {
  let t = FakeTransport()
  var failCreate = false
  var info: MaliGPUInfo { t.info }
  func createVM() throws(GPUError) -> (id: UInt32, userRange: UInt64) { try t.createVM() }
  func destroyVM(_ vm: UInt32) {}
  func createBuffer(size: Int, cpuCached: Bool) throws(GPUError) -> any MaliBuffer {
    if failCreate {
      failCreate = false
      throw .outOfMemory("the test's")
    }
    return try t.createBuffer(size: size, cpuCached: cpuCached)
  }
  func destroyBuffer(_ buffer: any MaliBuffer) { t.destroyBuffer(buffer) }
  func bind(vm: UInt32, buffer: any MaliBuffer, address: UInt64, gpuCacheable: Bool) throws(GPUError) {
    try t.bind(vm: vm, buffer: buffer, address: address, gpuCacheable: gpuCacheable)
  }
  func bindReadOnly(vm: UInt32, buffer: any MaliBuffer, size: Int, address: UInt64) throws(GPUError) {
    try t.bindReadOnly(vm: vm, buffer: buffer, size: size, address: address)
  }
  func unbind(vm: UInt32, address: UInt64, size: Int) { t.unbind(vm: vm, address: address, size: size) }
  func createGroup(vm: UInt32, ringSizes: [UInt32], priority: UInt32) throws(GPUError) -> UInt32 {
    try t.createGroup(vm: vm, ringSizes: ringSizes, priority: priority)
  }
  func destroyGroup(_ group: UInt32) { t.destroyGroup(group) }
  func groupState(_ group: UInt32) -> UInt32 { t.groupState(group) }
  func createSync() throws(GPUError) -> UInt32 { try t.createSync() }
  func destroySync(_ sync: UInt32) { t.destroySync(sync) }
  func readSync(_ sync: UInt32) -> UInt64 { t.readSync(sync) }
  func raiseSync(_ sync: UInt32, to value: UInt64) { t.raiseSync(sync, to: value) }
  func wait(sync: UInt32, value: UInt64, timeoutNanoseconds: UInt64) -> Bool {
    t.wait(sync: sync, value: value, timeoutNanoseconds: timeoutNanoseconds)
  }
  func nanoseconds() -> UInt64 { t.nanoseconds() }
  func pause(nanoseconds: UInt64) { t.pause(nanoseconds: nanoseconds) }
  func counterFrequency() -> UInt64 { t.counterFrequency() }
  func submit(group: UInt32, jobs: [MaliJob], waits: [(sync: UInt32, value: UInt64)],
              signals: [(sync: UInt32, value: UInt64)]) throws(GPUError) {
    try t.submit(group: group, jobs: jobs, waits: waits, signals: signals)
  }
}

/// A list that copies `from` into `to`: one step on the GPU.
private func copying(_ from: GPUMemory, _ to: GPUMemory) -> GPUCommandList {
  var list = GPUCommandList()
  list.copy(from, to: to, bytes: 64)
  return list
}

@Suite struct ReviewTests {
  /// gpucore(2): a fault that ends the group is found when the submission's value is waited for.
  @Test func aFaultIsFoundWaitingForAValueBeforeTheLast() throws {
    let (gpu, t) = try device()
    let a = try gpu.allocate(.upload, bytes: 64), b = try gpu.allocate(.device, bytes: 64)
    try gpu.graphicsQueue.submit(copying(a, b), wait: 0, signal: 1)
    try gpu.graphicsQueue.submit(copying(a, b), wait: 0, signal: 2)
    t.groupFault = 2
    #expect(throws: GPUError.self, "the chain never passed value 1's step") { try gpu.wait(1) }
  }

  /// gpucore(2): readback memory is the CPU's to read once the timeline has reached the signalled value.
  @Test func readbackIsMaintainedOnceCompletedSaysTheValueIsReached() throws {
    let (gpu, _) = try device()
    let a = try gpu.allocate(.upload, bytes: 64), r = try gpu.allocate(.readback, bytes: 64)
    let buffer = gpu.memories[r.handle]!.buffer as! FakeBuffer
    let before = buffer.maintenance
    try gpu.graphicsQueue.submit(copying(a, r), wait: 0, signal: 1)
    #expect(gpu.completed >= 1)
    #expect(buffer.maintenance > before, "a fence poll sees the value, and reads stale lines")
  }

  /// A wait for an earlier value must not take away the maintenance owed to a later one.
  @Test func anEarlierWaitLeavesALaterSubmissionItsMaintenance() throws {
    let (gpu, t) = try device()
    let a = try gpu.allocate(.upload, bytes: 64), r = try gpu.allocate(.readback, bytes: 64)
    let buffer = gpu.memories[r.handle]!.buffer as! FakeBuffer
    try gpu.graphicsQueue.submit(copying(a, r), wait: 0, signal: 1)
    try gpu.graphicsQueue.submit(copying(a, r), wait: 0, signal: 2)
    t.syncs[gpu.timeline] = 1  // the second is still running
    try gpu.wait(1)
    let afterFirst = buffer.maintenance
    t.syncs[gpu.timeline] = 2
    try gpu.wait(2)
    #expect(buffer.maintenance > afterFirst, "what the second wrote was never invalidated")
  }

  /// `wait` watches the chain's word and returns before the driver has raised the timeline.
  @Test func completedHasReachedTheValueWaitReturnsFor() throws {
    let (gpu, t) = try device()
    gpu.spinsForCompletion = true
    let a = try gpu.allocate(.upload, bytes: 64), b = try gpu.allocate(.device, bytes: 64)
    try gpu.graphicsQueue.submit(copying(a, b), wait: 0, signal: 1)
    t.syncs[gpu.timeline] = 0  // the driver's interrupt has not run
    gpu.chainRegion!.buffer.store(gpu.chainValue, at: 0)  // the GPU's last step has
    try gpu.wait(1)
    #expect(gpu.completed >= 1, "a fence waited for reads NOT_READY")
  }

  /// gpucore(2): a value no submission has signalled is refused at once.
  @Test func aWaitForAValueNeverSubmittedIsInvalid() throws {
    let (gpu, _) = try device()
    let a = try gpu.allocate(.upload, bytes: 64), b = try gpu.allocate(.device, bytes: 64)
    try gpu.graphicsQueue.submit(copying(a, b), wait: 0, signal: 2)
    try gpu.wait(1)
    do throws(GPUError) {
      try gpu.wait(3)
      Issue.record("a wait for a value nothing signals returned")
    } catch {
      if case .invalid = error {} else { Issue.record("\(error)") }
    }
  }

  /// A write between two passes of one image changes the counter their checksums are made with.
  @Test func aCopyBetweenTwoPassesInvalidatesTheFirstPassChecksums() throws {
    let (gpu, t) = try device()
    let pipeline = try trianglePipeline(gpu)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget | .copyDestination))
    let table = try #require(gpu.images[target.handle]!.crc).region.address
    let source = try gpu.allocate(.upload, bytes: 64 * 64 * 4)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
      r.draw(pipeline, root: 0x1000, vertices: 3)
    }
    list.copy(source, to: target, regions: [BufferImageRegion(imageExtent: Extent3D(width: 64, height: 64))])
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
      r.draw(pipeline, root: 0x1000, vertices: 3)
    }
    try gpu.run(list, signal: 1)
    // The CRC record in each pass's descriptor: the empty tile's word (bit 46 of it set), then the table's address.
    var counters: [UInt32] = []
    for (_, b) in t.bound {
      for i in 2..<(b.size / 4 - 1) {
        let low = b.pointer.load(fromByteOffset: 4 * i, as: UInt32.self)
        let high = b.pointer.load(fromByteOffset: 4 * i + 4, as: UInt32.self)
        if low != UInt32(truncatingIfNeeded: table) || high != UInt32(truncatingIfNeeded: table >> 32) { continue }
        let signature = b.pointer.load(fromByteOffset: 4 * i - 4, as: UInt32.self)
        if signature & (1 << 30) != 0 { counters.append(b.pointer.load(fromByteOffset: 4 * i - 8, as: UInt32.self) & 0xFFFF) }
      }
    }
    #expect(counters.count == 2, "the two passes' CRC records")
    #expect(Set(counters).count == 2, "both passes use one counter, \(counters): the second may skip tiles the copy changed")
  }

  @Test func aTimestampInsideAPassIsNotOrderedBeforeIt() throws {
    let (gpu, _) = try device()
    let pipeline = try trianglePipeline(gpu)
    let target = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget))
    let set = try gpu.makeQuerySet(.timestamp, count: 2)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: target, load: .clear(0, 0, 0, 1))])) { r in
      r.draw(pipeline, root: 0x1000, vertices: 3)
      r.writeTimestamp(set, index: 0, after: .all)
    }
    #expect(list.validate(features: gpu.limits.features) == nil)
    var held: [Region] = []
    let steps = try gpu.plan(list, held: &held)
    var order: [String] = []
    for s in steps {
      switch s {
      case .render: order.append("pass")
      case .timestamp: order.append("timestamp")
      case .dispatch: order.append("dispatch")
      }
    }
    #expect(order == ["pass", "timestamp"])
  }

  @Test func aDeviceLetsGoOfEveryBufferItMade() throws {
    let t = FakeTransport()
    do {
      let gpu = try MaliDevice(transport: t)
      _ = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget))
      _ = try gpu.makeQuerySet(.timestamp, count: 2)
    }
    #expect(t.destroyed == t.created, "the CRC table and the query set")
  }

  @Test func aBufferThatIsNotMadeGivesItsAddressBack() throws {
    let t = FailingTransport()
    let gpu = try MaliDevice(transport: t)
    let first = try gpu.allocate(.upload, bytes: 4096)
    t.failCreate = true
    #expect(throws: GPUError.self) { try gpu.allocate(.upload, bytes: 4096) }
    let next = try gpu.allocate(.upload, bytes: 4096)
    #expect(next.address == first.address + 4096 + 2 * UInt64(MaliDevice.tailBytes), "the failed allocation's range is lost")
  }

  /// gpucore(2): a frame loop makes no buffer. A sampler written again as it was is no change to the heap.
  @Test func aDescriptorWrittenAgainMakesNoNewHeapCopy() throws {
    let (gpu, t) = try device()
    try gpu.writeSampler(1, SamplerDescriptor(filter: .nearest))
    var held: [Region] = []
    _ = try gpu.snapshotHeap(held: &held)
    let made = t.created
    try gpu.writeSampler(1, SamplerDescriptor(filter: .nearest))
    _ = try gpu.snapshotHeap(held: &held)
    #expect(t.created == made)
  }
}
