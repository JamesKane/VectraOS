// SPDX-License-Identifier: BSD-3-Clause

// Component review of Venus (docs/review.md, wave: graphics): one failing check for each finding
// that can be reached without a renderer. Each test says what is wrong, where, and what it expects once
// that is fixed. They fail on purpose until then.

import TDVenus
import Testing
import Venus

@testable import VenusDriver

/// A transport that keeps books: what it made and what was given back, and whether the driver's lock was held
/// while it blocked.
final class BookkeepingTransport: VenusTransport {
  var capset: [UInt8]
  var lockDepth = 0
  var waitsWithLockHeld = 0
  var waits = 0
  var timelineCount: UInt32 = 64
  var live: [UInt32: (UnsafeMutableRawPointer, Int)] = [:]
  var liveSyncs: Set<UInt32> = []
  var next: UInt32 = 1
  var firstRegion: UnsafeMutableRawPointer?
  var failSubmits = false
  var lossesSaid = 0
  func lost(_ why: String) { lossesSaid += 1 }
  var onSubmit: (([UInt8]) -> Void)?

  init() {
    var c = [UInt8](repeating: 0, count: 160)
    c[0] = 1  // wire format 1
    let version: UInt32 = 1 << 22 | 3 << 12
    for i in 0..<4 { c[4 + i] = UInt8(truncatingIfNeeded: version >> (8 * UInt32(i))) }
    capset = c
  }

  func lock() { lockDepth += 1 }
  func unlock() { lockDepth -= 1 }
  func createSharedMemory(size: Int) throws(VenusLost) -> (resource: UInt32, address: UnsafeMutableRawPointer) {
    let p = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
    let id = next
    next += 1
    live[id] = (p, size)
    if firstRegion == nil { firstRegion = p }
    return (id, p)
  }
  func createBlob(id: UInt64, size: Int, flags: UInt32) throws(VenusLost) -> (resource: UInt32, address: UnsafeMutableRawPointer?) {
    throw VenusLost()
  }
  func release(resource: UInt32, address: UnsafeMutableRawPointer?, size: Int) {
    if let (p, _) = live.removeValue(forKey: resource) { p.deallocate() }
  }
  func createSync(_ initial: UInt64) throws(VenusLost) -> UInt32 {
    let id = next
    next += 1
    liveSyncs.insert(id)
    return id
  }
  func destroySync(_ id: UInt32) { liveSyncs.remove(id) }
  func readSync(_ id: UInt32) throws(VenusLost) -> UInt64 { 0 }
  func writeSync(_ id: UInt32, _ value: UInt64) throws(VenusLost) {}
  func submit(_ stream: [UInt8], timeline: UInt32, syncs: [(id: UInt32, value: UInt64)]) throws(VenusLost) {
    if failSubmits { throw VenusLost() }
    onSubmit?(stream)
  }
  func wait(_ syncs: [(id: UInt32, value: UInt64)], any: Bool, timeoutNanoseconds: UInt64) throws(VenusLost) -> Bool {
    waits += 1
    if lockDepth > 0 { waitsWithLockHeld += 1 }
    return true
  }
  var timelines: UInt32 { timelineCount }
  func pause(nanoseconds: UInt64) {}
  func exportVMO(resource: UInt32) -> UInt64? { nil }
  var canExportVMOs: Bool { false }
}

@Suite struct ReviewTests {
  /// Driver/Context.swift VenusContext.init, Ring.swift VenusRing.init: the context takes the reply stream's
  /// memory and the CPU sync, then the ring takes its memory; when the ring's creation is refused the init throws
  /// with `ring` unassigned, so the class never finishes initializing, its deinit never runs, and the reply
  /// memory, the sync and the ring's memory stay with the transport for good. Expected: all given back.
  @Test func aContextWhoseRingFailsToStartGivesBackWhatItTook() {
    let t = BookkeepingTransport()
    t.failSubmits = true
    var threw = false
    do { _ = try VenusContext(t) } catch { threw = true }
    #expect(threw)
    #expect(t.live.isEmpty, "shared memory left with the transport: \(t.live.count) regions")
    #expect(t.liveSyncs.isEmpty, "syncs left with the transport: \(t.liveSyncs.count)")
  }

  /// Driver/Driver.swift rendererWait (and every `call`): the transport's lock is held while the call's reply is
  /// waited for, and a fence wait is a call of up to a second. Any other thread's Vulkan command (a submit that
  /// would signal that very fence) stands behind the lock for that second, and the waiter, taking the lock again
  /// at once, may win it again. Expected: the blocking wait runs without the lock.
  @Test func aFenceWaitDoesNotHoldTheDriversLockWhileItBlocks() throws {
    let t = BookkeepingTransport()
    let context = try VenusContext(t, direct: true)
    let region = try #require(t.firstRegion)
    t.onSubmit = { _ in
      var e = VenusEncoder()
      Venus.vkWaitForFences_encodeReply(&e, VK_SUCCESS, nil, 0, nil, 1, 0)
      e.bytes.withUnsafeBytes { region.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }
    let r = rendererWait(context, nil, nil, 0, waitAll: 1, timeout: 0)
    #expect(r == VK_SUCCESS)
    #expect(t.waitsWithLockHeld == 0, "the transport blocked \(t.waitsWithLockHeld) time(s) with the driver's lock held")
  }

  /// Context.swift newTimeline: timelines are the transport's count (one of them the CPU's), not 64, and one a
  /// destroyed device gave back is handed out again, so a program that makes devices without end never runs out.
  @Test func timelinesAreBoundedByTheTransportAndRecycled() throws {
    let t = BookkeepingTransport()
    t.timelineCount = 4
    let context = try VenusContext(t, direct: true)
    #expect(context.newTimeline() == 1)
    #expect(context.newTimeline() == 2)
    #expect(context.newTimeline() == 3)
    #expect(context.newTimeline() == nil)
    context.releaseTimeline(2)
    #expect(context.newTimeline() == 2)
    #expect(context.newTimeline() == nil)
  }

  /// Driver.swift rendererWait: a fence a queue's submission named is waited on by its queue's sync, the transport
  /// blocking with the driver's lock free, and the wait is that one call.
  @Test func aFenceOfASubmissionIsWaitedOnItsSyncWithoutTheLock() throws {
    let t = BookkeepingTransport()
    let context = try VenusContext(t, direct: true)
    let fence = FenceState(context)
    fence.sync = 7
    fence.value = 3
    var handle: VkFence? = unsafe VenusHandle.make(id: context.newID(), state: fence, dispatchable: false)
    defer { unsafe VenusHandle.free(handle) }
    let r = unsafe rendererWait(context, nil, &handle, 1, waitAll: 1, timeout: 1_000_000)
    #expect(r == VK_SUCCESS)
    #expect(t.waits == 1)
    #expect(t.waitsWithLockHeld == 0)
  }

  /// A fence no submission has named since its reset has no sync: the wait looks again, and times out.
  @Test func aFenceNeverSubmittedTimesOut() throws {
    let t = BookkeepingTransport()
    let context = try VenusContext(t, direct: true)
    var handle: VkFence? = unsafe VenusHandle.make(id: context.newID(), state: FenceState(context), dispatchable: false)
    defer { unsafe VenusHandle.free(handle) }
    #expect(unsafe rendererWait(context, nil, &handle, 1, waitAll: 1, timeout: 3_000_000) == VK_TIMEOUT)
    #expect(t.waits == 0)
  }

  /// Driver.swift vkDestroyCommandPool and vkFreeCommandBuffers: the pool keeps the buffers made from it, a freed
  /// buffer leaves it, and destroying the pool frees the rest.
  @Test func aCommandPoolKeepsItsBuffersAndFreesThemWhenDestroyed() throws {
    let t = BookkeepingTransport()
    let context = try VenusContext(t, direct: true)
    let device = unsafe VenusHandle.make(id: context.newID(), state: InstanceState(context), dispatchable: true)
    defer { unsafe VenusHandle.free(device) }
    let pool = PoolState(context)
    let poolHandle = unsafe VenusHandle.make(id: context.newID(), state: pool, dispatchable: false)
    var buffers: [VkCommandBuffer?] = []
    for _ in 0..<3 {
      let b = unsafe VenusHandle.make(id: context.newID(), state: CommandBufferState(context), dispatchable: true)
      buffers.append(b)
      unsafe pool.buffers.append(b)
    }
    unsafe buffers.withUnsafeBufferPointer { b in
      venus_vkFreeCommandBuffers(device, poolHandle, 1, b.baseAddress)
    }
    #expect(pool.buffers.count == 2)
    venus_vkDestroyCommandPool(device, poolHandle, nil)
    #expect(pool.buffers.isEmpty)
  }

  /// Driver.swift vkFlushMappedMemoryRanges: only the ranges of non-coherent memory go to the host.
  @Test func onlyNonCoherentRangesAreForwarded() throws {
    let t = BookkeepingTransport()
    let context = try VenusContext(t, direct: true)
    let coherent = MemoryState(context)
    let loose = MemoryState(context)
    loose.coherent = false
    let a = unsafe VenusHandle.make(id: context.newID(), state: coherent, dispatchable: false)
    let b = unsafe VenusHandle.make(id: context.newID(), state: loose, dispatchable: false)
    defer { unsafe VenusHandle.free(a); unsafe VenusHandle.free(b) }
    var ranges = [VkMappedMemoryRange(), VkMappedMemoryRange()]
    unsafe ranges[0].memory = a
    unsafe ranges[1].memory = b
    let sent = unsafe ranges.withUnsafeBufferPointer { unsafe nonCoherent(2, $0.baseAddress) }
    #expect(sent.count == 1)
    #expect(unsafe sent[0].memory == b)
  }

  /// Driver.swift vkAllocateMemory: memory the renderer made and the transport can't map (its table of mappings is full) is out of
  /// memory, given back to the renderer; the context isn't lost, and says nothing of the kind.
  @Test func memoryThatCantBeMappedIsOutOfMemoryAndTheContextGoesOn() throws {
    let t = BookkeepingTransport()  // its createBlob fails
    let context = try VenusContext(t, direct: true)
    let region = try #require(t.firstRegion)
    let physical = PhysicalDeviceState(context)
    withUnsafeMutableBytes(of: &physical.memory.memoryTypes) { b in
      b.storeBytes(of: VkMemoryType(propertyFlags: 2 | 4, heapIndex: 0), as: VkMemoryType.self)
    }
    let device = unsafe VenusHandle.make(id: context.newID(), state: DeviceState(context, physical: physical), dispatchable: true)
    defer { unsafe VenusHandle.free(device) }
    var streams: [[UInt8]] = []
    t.onSubmit = { stream in
      streams.append(stream)
      var e = VenusEncoder()
      var none: VkDeviceMemory?
      Venus.vkAllocateMemory_encodeReply(&e, VK_SUCCESS, nil, nil, nil, &none)
      e.bytes.withUnsafeBytes { region.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }
    var info = VkMemoryAllocateInfo()
    info.allocationSize = 100
    var memory: VkDeviceMemory?
    #expect(venus_vkAllocateMemory(device, &info, nil, &memory) == VK_ERROR_OUT_OF_DEVICE_MEMORY)
    #expect(memory == nil && !context.lost && t.lossesSaid == 0)
    // The allocation, then what gives it back.
    #expect(streams.count == 2)
    #expect(streams.last.map { Array($0.prefix(4)) } == [22, 0, 0, 0], "vkFreeMemory is command 22")
  }
}
