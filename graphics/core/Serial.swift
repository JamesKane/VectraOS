// SPDX-License-Identifier: BSD-3-Clause

// A device that one thread at a time uses (gpucore(2)). A backend is written for a single caller: its tables of regions,
// images and pipelines, its heap and its timeline bookkeeping have no lock. A client with threads (an application of the
// Vulkan layer, whose objects any thread may create and destroy) gives its device to `SerialDevice`, which holds one lock for
// the length of each call, a wait included: no call of the layer waits for work another thread has yet to submit, so a
// wait that holds the device holds it only until the GPU is done.

// Tier 1 and the host have Synchronization's Mutex; the Embedded programs (the tier 0 user libraries that link the core) do not, and
// are single-threaded: they have no SerialDevice.
#if !hasFeature(Embedded)
import Synchronization

/// A lock the calls of one device share.
public final class DeviceGate: Sendable {
  private let lock = Mutex<Void>(())
  public init() {}

  /// Runs `body` holding the lock.
  public func run<R: Sendable>(_ body: () -> R) -> R { lock.withLock { _ in body() } }

  /// Runs a call that may throw `GPUError`, holding the lock.
  public func call<R: Sendable>(_ body: () throws(GPUError) -> R) throws(GPUError) -> R {
    let r: Result<R, GPUError> = lock.withLock { _ in Result { () throws(GPUError) -> R in try body() } }
    return try r.get()
  }
}

/// The queue of a `SerialDevice`: its submissions take the device's lock.
public final class SerialQueue: GPUQueue, @unchecked Sendable {
  let inner: any GPUQueue
  let gate: DeviceGate
  init(_ inner: any GPUQueue, gate: DeviceGate) {
    self.inner = inner
    self.gate = gate
  }

  public func submit(_ list: GPUCommandList, wait: UInt64, signal: UInt64) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.submit(list, wait: wait, signal: signal) }
  }

  public func bindSparse(_ bindings: SparseBindings, wait: UInt64, signal: UInt64) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.bindSparse(bindings, wait: wait, signal: signal) }
  }
}

/// A device whose every call is made holding one lock, so threads may share it (so it is Sendable though its inner device
/// is not: every use of `inner` is under `gate`).
public final class SerialDevice: GPUDevice, @unchecked Sendable {
  public let inner: any GPUDevice
  public let gate: DeviceGate
  private let graphics: SerialQueue
  private let compute: SerialQueue?

  public init(_ inner: any GPUDevice) {
    self.inner = inner
    let gate = DeviceGate()
    self.gate = gate
    graphics = SerialQueue(inner.graphicsQueue, gate: gate)
    compute = inner.computeQueue.map { SerialQueue($0, gate: gate) }
  }

  public var name: String { inner.name }
  public var backend: String { inner.backend }
  public var limits: DeviceLimits { gate.run { inner.limits } }
  public var graphicsQueue: any GPUQueue { graphics }
  public var computeQueue: (any GPUQueue)? { compute }
  public var priority: GPUPriority { gate.run { inner.priority } }
  public var grantedPriorities: [GPUPriority] { gate.run { inner.grantedPriorities } }
  public var completed: UInt64 { gate.run { inner.completed } }

  public func requestPriority(_ priority: GPUPriority) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.requestPriority(priority) }
  }

  public func allocate(_ intent: MemoryIntent, bytes: Int) throws(GPUError) -> GPUMemory {
    try gate.call { () throws(GPUError) in try inner.allocate(intent, bytes: bytes) }
  }

  public func free(_ memory: GPUMemory) { gate.run { inner.free(memory) } }

  public func makeImage(_ descriptor: ImageDescriptor) throws(GPUError) -> GPUImage {
    try gate.call { () throws(GPUError) in try inner.makeImage(descriptor) }
  }

  public func destroy(_ image: GPUImage) { gate.run { inner.destroy(image) } }

  public func writeTexture(_ index: UInt32, _ image: GPUImage) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.writeTexture(index, image) }
  }

  public func writeSampler(_ index: UInt32, _ sampler: SamplerDescriptor) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.writeSampler(index, sampler) }
  }

  public func writeStorageImage(_ index: UInt32, _ image: GPUImage) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.writeStorageImage(index, image) }
  }

  public func writeTexture(_ index: UInt32, _ view: ImageView) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.writeTexture(index, view) }
  }

  public func writeStorageImage(_ index: UInt32, _ view: ImageView) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.writeStorageImage(index, view) }
  }

  public func writeTexelBuffer(_ index: UInt32, _ view: BufferView) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.writeTexelBuffer(index, view) }
  }

  public func writeStorageTexelBuffer(_ index: UInt32, _ view: BufferView) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.writeStorageTexelBuffer(index, view) }
  }

  public func makeGraphicsPipeline(_ descriptor: GraphicsPipelineDescriptor) throws(GPUError) -> GPUPipeline {
    try gate.call { () throws(GPUError) in try inner.makeGraphicsPipeline(descriptor) }
  }

  public func makeComputePipeline(spirv: [UInt8]) throws(GPUError) -> GPUPipeline {
    try gate.call { () throws(GPUError) in try inner.makeComputePipeline(spirv: spirv) }
  }

  public func makeComputePipeline(spirv: [UInt8], specialization: [SpecializationConstant]) throws(GPUError) -> GPUPipeline {
    try gate.call { () throws(GPUError) in try inner.makeComputePipeline(spirv: spirv, specialization: specialization) }
  }

  public func makeComputePipeline(spirv: [UInt8], specialization: [SpecializationConstant], subgroups: SubgroupRequirement) throws(GPUError) -> GPUPipeline {
    try gate.call { () throws(GPUError) in try inner.makeComputePipeline(spirv: spirv, specialization: specialization, subgroups: subgroups) }
  }

  public func destroy(_ pipeline: GPUPipeline) { gate.run { inner.destroy(pipeline) } }

  public func makeQuerySet(_ kind: QueryKind, count: Int) throws(GPUError) -> GPUQuerySet {
    try gate.call { () throws(GPUError) in try inner.makeQuerySet(kind, count: count) }
  }

  public func destroy(_ set: GPUQuerySet) { gate.run { inner.destroy(set) } }

  public func results(_ set: GPUQuerySet, first: Int, count: Int) throws(GPUError) -> [UInt64] {
    try gate.call { () throws(GPUError) in try inner.results(set, first: first, count: count) }
  }

  public func wait(_ value: UInt64) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.wait(value) }
  }

  public func wait(_ value: UInt64, timeoutNanoseconds: UInt64) throws(GPUError) -> Bool {
    try gate.call { () throws(GPUError) in try inner.wait(value, timeoutNanoseconds: timeoutNanoseconds) }
  }

  public func exportHandle(_ memory: GPUMemory) -> UInt64? { gate.run { inner.exportHandle(memory) } }
  public func exportHandle(_ image: GPUImage) -> UInt64? { gate.run { inner.exportHandle(image) } }
  public func exportWindowHandle(_ image: GPUImage) -> (handle: UInt64, rowBytes: Int)? { gate.run { inner.exportWindowHandle(image) } }
  public func venusFrameCopy(bytes: Int) -> (any VenusFrameCopy)? { gate.run { inner.venusFrameCopy(bytes: bytes) } }
  public func timelineHandle() -> UInt64? { gate.run { inner.timelineHandle() } }

  public func importHandle(_ vmo: UInt64, intent: MemoryIntent, bytes: Int) throws(GPUError) -> GPUMemory {
    try gate.call { () throws(GPUError) in try inner.importHandle(vmo, intent: intent, bytes: bytes) }
  }

  public func importHandle(_ vmo: UInt64, as descriptor: ImageDescriptor, rowBytes: Int) throws(GPUError) -> GPUImage {
    try gate.call { () throws(GPUError) in try inner.importHandle(vmo, as: descriptor, rowBytes: rowBytes) }
  }

  public func makeSparseBuffer(bytes: Int, flags: SparseFlags) throws(GPUError) -> GPUMemory {
    try gate.call { () throws(GPUError) in try inner.makeSparseBuffer(bytes: bytes, flags: flags) }
  }

  public func sparseRequirements(_ buffer: GPUMemory) throws(GPUError) -> SparseMemoryRequirements {
    try gate.call { () throws(GPUError) in try inner.sparseRequirements(buffer) }
  }

  public func sparseRequirements(_ image: GPUImage) throws(GPUError) -> SparseMemoryRequirements {
    try gate.call { () throws(GPUError) in try inner.sparseRequirements(image) }
  }

  public func sparseImageRequirements(_ image: GPUImage) throws(GPUError) -> [SparseImageRequirements] {
    try gate.call { () throws(GPUError) in try inner.sparseImageRequirements(image) }
  }

  public func sparseImageFormats(_ format: PixelFormat, dimension: ImageDimension, samples: UInt32, usage: ImageUsage)
    -> [SparseImageFormatProperties]
  {
    gate.run { inner.sparseImageFormats(format, dimension: dimension, samples: samples, usage: usage) }
  }

  public func placedRequirements(_ image: GPUImage) throws(GPUError) -> PlacedRequirements {
    try gate.call { () throws(GPUError) in try inner.placedRequirements(image) }
  }

  public func placedLayout(_ image: GPUImage, aspect: ImageAspects, mip: UInt32, layer: UInt32) throws(GPUError) -> PlacedLayout {
    try gate.call { () throws(GPUError) in try inner.placedLayout(image, aspect: aspect, mip: mip, layer: layer) }
  }

  public func place(_ image: GPUImage, in memory: GPUMemory, offset: Int) throws(GPUError) {
    try gate.call { () throws(GPUError) in try inner.place(image, in: memory, offset: offset) }
  }
}

#endif // !hasFeature(Embedded)
