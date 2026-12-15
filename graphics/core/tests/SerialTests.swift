// SPDX-License-Identifier: BSD-3-Clause

// A device made to be shared by threads (SerialDevice): the calls of one device never run at once, so a backend with no lock of its own
// (the fake here appends to arrays without one) keeps its tables whole. The check is of the mechanism: if two calls ran at once the
// device would see them overlap, whatever the threads' timing.

import Foundation
import Testing

@testable import GPUCore

/// A device that notes whether a call began while another had not ended.
final class OverlapDevice: GPUDevice {
  let inner = FakeDevice(features: nil)
  private let state = NSLock()
  private var inside = 0
  private(set) var overlapped = false
  private(set) var calls = 0

  func enter() {
    state.lock()
    inside += 1
    if inside > 1 { overlapped = true }
    calls += 1
    state.unlock()
    // Long enough for another thread, were one let in, to arrive.
    Thread.sleep(forTimeInterval: 0.0002)
    state.lock()
    inside -= 1
    state.unlock()
  }

  var name: String { inner.name }
  var backend: String { inner.backend }
  var limits: DeviceLimits { inner.limits }
  var graphicsQueue: any GPUQueue { inner.graphicsQueue }
  var computeQueue: (any GPUQueue)? { nil }
  var completed: UInt64 { inner.completed }
  func allocate(_ intent: MemoryIntent, bytes: Int) throws(GPUError) -> GPUMemory {
    enter()
    return try inner.allocate(intent, bytes: bytes)
  }
  func free(_ memory: GPUMemory) {
    enter()
    inner.free(memory)
  }
  func makeImage(_ descriptor: ImageDescriptor) throws(GPUError) -> GPUImage { try inner.makeImage(descriptor) }
  func destroy(_ image: GPUImage) { inner.destroy(image) }
  func writeTexture(_ index: UInt32, _ image: GPUImage) throws(GPUError) { try inner.writeTexture(index, image) }
  func writeSampler(_ index: UInt32, _ sampler: SamplerDescriptor) throws(GPUError) { try inner.writeSampler(index, sampler) }
  func writeStorageImage(_ index: UInt32, _ image: GPUImage) throws(GPUError) { try inner.writeStorageImage(index, image) }
  func makeGraphicsPipeline(_ descriptor: GraphicsPipelineDescriptor) throws(GPUError) -> GPUPipeline {
    try inner.makeGraphicsPipeline(descriptor)
  }
  func makeComputePipeline(spirv: [UInt8]) throws(GPUError) -> GPUPipeline { try inner.makeComputePipeline(spirv: spirv) }
  func destroy(_ pipeline: GPUPipeline) { inner.destroy(pipeline) }
  func makeQuerySet(_ kind: QueryKind, count: Int) throws(GPUError) -> GPUQuerySet { try inner.makeQuerySet(kind, count: count) }
  func destroy(_ set: GPUQuerySet) { inner.destroy(set) }
  func results(_ set: GPUQuerySet, first: Int, count: Int) throws(GPUError) -> [UInt64] {
    try inner.results(set, first: first, count: count)
  }
  func wait(_ value: UInt64) throws(GPUError) { try inner.wait(value) }
}

@Suite struct SerialDeviceTests {
  @Test func aSerialDeviceRunsOneThreadsCallAtATime() throws {
    let device = OverlapDevice()
    let shared = SerialDevice(device)
    let threads = 4
    let each = 25
    let done = DispatchGroup()
    for _ in 0..<threads {
      done.enter()
      Thread.detachNewThread {
        for _ in 0..<each {
          if let m = try? shared.allocate(.upload, bytes: 64) { shared.free(m) }
        }
        done.leave()
      }
    }
    done.wait()
    #expect(!device.overlapped, "two calls were inside the device at once")
    // Each thread made each of its allocations and freed it: two calls each.
    #expect(device.calls == threads * each * 2)
  }

  @Test func aSerialDeviceIsTheDeviceItWraps() throws {
    let device = FakeDevice(features: nil)
    let shared = SerialDevice(device)
    #expect(shared.name == device.name && shared.backend == device.backend)
    #expect(shared.limits.heapTextures == device.limits.heapTextures)
    let m = try shared.allocate(.upload, bytes: 128)
    #expect(m.size == 128)
    shared.free(m)
    // A queue's submission goes through the wrapper's queue to the device's, and the timeline is the device's.
    try shared.graphicsQueue.submit(GPUCommandList(), wait: 0, signal: 1)
    #expect(shared.completed == 1 && device.completed == 1)
    #expect(shared.computeQueue == nil)
    // An error is the device's.
    #expect(throws: GPUError.self) { try shared.allocate(.upload, bytes: 0) }
  }
}

@Suite struct TimedWaitTests {
  /// A timed wait says whether the timeline reached the value, and a value nothing signals is refused by the rule, not waited for.
  @Test func aTimedWaitAnswersWhetherTheTimelineReachedTheValue() throws {
    let device = FakeDevice()
    device.reached = 5
    #expect(try device.wait(5, timeoutNanoseconds: 1))
    #expect(try device.wait(3, timeoutNanoseconds: 0))
    #expect(try !device.wait(6, timeoutNanoseconds: 1_000))
    // Through a serial device it is the same answer.
    let shared = SerialDevice(device)
    #expect(try shared.wait(5, timeoutNanoseconds: 1))
    #expect(try !shared.wait(6, timeoutNanoseconds: 1))
  }

  /// A device with no timed wait of its own answers what it has now.
  @Test func aDeviceWithoutATimedWaitAnswersWhatItHasNow() throws {
    let device = OverlapDevice()
    #expect(try device.wait(0, timeoutNanoseconds: 1_000_000))
  }
}
