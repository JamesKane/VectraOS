// SPDX-License-Identifier: BSD-3-Clause

// The contract a native GPU driver implements (D174 section 1; gpucore(2)).
// A backend is a class that conforms to `GPUDevice` and hands out its queues.
// Loinnir and the Vulkan layer (D174 section 4) are written on these two
// protocols and nothing beside them.
//
// The rules a backend keeps:
//
//  - Memory is by intent. `allocate` gives 64-bit GPU addresses valid for the
//    allocation's life, and a CPU pointer where the intent says so. The bytes
//    behind a pointer of `.upload` memory are the GPU's to read from the next
//    `submit` on; a `.readback` allocation's are the CPU's to read once the
//    timeline has reached the value that submission signalled.
//  - There is one bindless heap per device, five arrays: textures (sampled
//    images), samplers, storage images, and uniform and storage texel buffers. The caller owns the indices: it
//    writes a slot, and a shader names the slot. A slot may be rewritten at
//    any time; work already submitted keeps the descriptor it was submitted
//    with. Slots the device's limits give; past them a write is `.invalid`.
//  - Every pipeline has the one layout: the heap, and 16 bytes of root
//    pointer (the first 8 bytes of push constants, as a SPIR-V
//    `PushConstant` block of one buffer reference). Compute and graphics
//    pipelines alike.
//  - Image layouts are the device's. It moves an image to what each command
//    needs and back to what rests it: sampled images rest ready to sample.
//  - A device has one timeline: a counter that only goes up, which the GPU
//    class's counters (D121, D25) are. `submit` waits for `wait` (0: no wait)
//    and signals `signal`, which must be greater than any value this device
//    has signalled. `completed` is the highest value reached.
//  - Destroying or freeing is always safe: the device keeps the resource
//    until everything submitted before the call has finished.
//  - A list is judged by `GPUCommandList.validate` first; a refusal of a feature
//    is `.unsupported`, a list of the wrong shape `.invalid`.

public protocol GPUQueue: AnyObject {
  /// Runs `list` once the timeline reaches `wait` (0 for no wait), and sets the timeline to `signal` when
  /// it is done. Lists on one queue run in the order submitted.
  func submit(_ list: GPUCommandList, wait: UInt64, signal: UInt64) throws(GPUError)
  /// Binds pages of memory into sparse resources (Sparse.swift) once the timeline reaches `wait` and everything submitted on
  /// the queue before it has finished, and sets the timeline to `signal` when the binds are done; the queue's later
  /// submissions run after them. `.unsupported` where the device has no sparse resources (the default).
  func bindSparse(_ bindings: SparseBindings, wait: UInt64, signal: UInt64) throws(GPUError)
}

public protocol GPUDevice: AnyObject {
  /// The GPU's name, and the backend that drives it ("vulkan", "mali").
  var name: String { get }
  var backend: String { get }
  var limits: DeviceLimits { get }

  /// The queue that draws and computes, and a queue for compute alone where the GPU has one
  /// (`limits.features.computeQueue`).
  var graphicsQueue: any GPUQueue { get }
  var computeQueue: (any GPUQueue)? { get }

  /// The priority this device's queues run at (D198): `.medium` until `requestPriority` says otherwise.
  var priority: GPUPriority { get }
  /// The priorities the process may ask for: low and medium always, high and realtime when it holds the right (the
  /// compositor does; an application doesn't). A device with no priorities has only `.medium`.
  var grantedPriorities: [GPUPriority] { get }
  /// Runs this device's queues at `priority` from now on: `GPUError.notPermitted` when the process has no right to it,
  /// `.invalid` when work has been submitted already at another priority (a device takes one, before its first submit), and
  /// `.unsupported` where the device has no priorities. A device asked for what it has succeeds and changes nothing.
  func requestPriority(_ priority: GPUPriority) throws(GPUError)

  // Memory.
  func allocate(_ intent: MemoryIntent, bytes: Int) throws(GPUError) -> GPUMemory
  func free(_ memory: GPUMemory)

  // Images and the heap.
  func makeImage(_ descriptor: ImageDescriptor) throws(GPUError) -> GPUImage
  func destroy(_ image: GPUImage)
  /// Puts a sampled image in texture slot `index`.
  func writeTexture(_ index: UInt32, _ image: GPUImage) throws(GPUError)
  func writeSampler(_ index: UInt32, _ sampler: SamplerDescriptor) throws(GPUError)
  /// Puts a storage image in slot `index`.
  func writeStorageImage(_ index: UInt32, _ image: GPUImage) throws(GPUError)
  /// The same for a view: part of an image, another format of it, an array, a cube or a volume (`DeviceFeatures.imageViews`).
  /// A device that has none of those leaves these to their defaults, which take a view of the whole image and refuse the rest.
  func writeTexture(_ index: UInt32, _ view: ImageView) throws(GPUError)
  func writeStorageImage(_ index: UInt32, _ view: ImageView) throws(GPUError)
  /// Puts a uniform texel buffer in slot `index` of the heap's texel-buffer array (`DeviceFeatures.uniformTexelBuffers`).
  /// The two texel-buffer arrays are the heap's own, apart from the images': a buffer view is not an image, and a device
  /// that holds the two kinds in different descriptors keeps them in different arrays. A device without them keeps the
  /// default, which refuses.
  func writeTexelBuffer(_ index: UInt32, _ view: BufferView) throws(GPUError)
  /// Puts a storage texel buffer in slot `index` of the heap's storage-texel-buffer array (`DeviceFeatures.storageTexelBuffers`).
  func writeStorageTexelBuffer(_ index: UInt32, _ view: BufferView) throws(GPUError)

  // Pipelines, made from SPIR-V by the device's compiler.
  func makeGraphicsPipeline(_ descriptor: GraphicsPipelineDescriptor) throws(GPUError) -> GPUPipeline
  func makeComputePipeline(spirv: [UInt8]) throws(GPUError) -> GPUPipeline
  /// A compute pipeline with values for the module's specialization constants (`DeviceFeatures.specializationConstants`).
  func makeComputePipeline(spirv: [UInt8], specialization: [SpecializationConstant]) throws(GPUError) -> GPUPipeline
  /// A compute pipeline whose shader runs in subgroups of the required size, and in full ones where asked
  /// (`DeviceFeatures.subgroupSizeControl` and `computeFullSubgroups`; the size within `DeviceLimits.requiredSubgroupSizes`).
  func makeComputePipeline(spirv: [UInt8], specialization: [SpecializationConstant], subgroups: SubgroupRequirement) throws(GPUError) -> GPUPipeline
  func destroy(_ pipeline: GPUPipeline)

  // Queries.
  func makeQuerySet(_ kind: QueryKind, count: Int) throws(GPUError) -> GPUQuerySet
  func destroy(_ set: GPUQuerySet)
  /// The results of `count` queries from `first`, once the work that wrote them has completed.
  func results(_ set: GPUQuerySet, first: Int, count: Int) throws(GPUError) -> [UInt64]

  // The timeline.
  /// The highest value the timeline has reached.
  var completed: UInt64 { get }
  /// Until the timeline reaches `value`.
  func wait(_ value: UInt64) throws(GPUError)
  /// Until the timeline reaches `value` or `timeoutNanoseconds` have passed, counted from the call: whether it reached it. A device
  /// with no timed wait (the default) answers what it has: whether it is there now.
  func wait(_ value: UInt64, timeoutNanoseconds: UInt64) throws(GPUError) -> Bool

  /// A new handle (a system handle: a VMO) to `memory`'s pages, to give another process; nil for memory that wasn't allocated
  /// `shared`, and where the device can't share memory that way (the default).
  func exportHandle(_ memory: GPUMemory) -> UInt64?

  /// A new handle (a VMO, with the rights to be transferred, read and measured, not mapped) to a `scanout` image's
  /// pages, for a display to show them; nil where the device can't (the default), or the image is not laid out as the
  /// display reads it.
  func exportHandle(_ image: GPUImage) -> UInt64?

  /// A new handle (a VMO another process may map, read and import) to a `scanout` image's own pages, for a window to be
  /// given (`makePresentImage`), and the bytes from one of its rows to the next as the device laid them out (a multiple of its
  /// linear row alignment: 64 on Mali). nil where the device can't (the default).
  func exportWindowHandle(_ image: GPUImage) -> (handle: UInt64, rowBytes: Int)?

  /// Venus's alone: a Memory of `bytes` for a window's frame that the CPU copies the frame into, since a virtual card's memory
  /// can't be given away. nil on every other device (the default), whose frames no CPU copies.
  func venusFrameCopy(bytes: Int) -> (any VenusFrameCopy)?

  /// A new handle to a kernel counter that tracks the timeline: it reads at least `v` once the timeline has reached `v`,
  /// and its holder may read it and wait on it, not add to it. A window's images take it as their acquire counter, so a
  /// present names the value the GPU's work signals and no CPU waits for it. nil where the device's timeline is no such
  /// counter (the default).
  func timelineHandle() -> UInt64?

  /// Memory over the pages of a handle another process gave (a VMO: the other half of `exportHandle`), `bytes` of it,
  /// as the intent says it is mapped. The device doesn't take the handle: it maps its own reference to the pages.
  /// `.unsupported` where the device can't (the default; `DeviceFeatures.importHandle`).
  func importHandle(_ vmo: UInt64, intent: MemoryIntent, bytes: Int) throws(GPUError) -> GPUMemory

  /// An image over the pages of a handle: one level of the descriptor's texels in rows `rowBytes` apart, as a window's image
  /// is (`exportWindowHandle`). `.unsupported` where the device can't (the default), or the rows break its rule for a linear
  /// plane.
  func importHandle(_ vmo: UInt64, as descriptor: ImageDescriptor, rowBytes: Int) throws(GPUError) -> GPUImage

  // Sparse resources (Sparse.swift; `DeviceFeatures.sparseBinding`). A device without them keeps the defaults, which refuse.
  /// A buffer of `bytes` with an address and no pages, `.device` memory a list uses like any other once its pages are bound
  /// (`GPUQueue.bindSparse`). Freed with `free`.
  func makeSparseBuffer(bytes: Int, flags: SparseFlags) throws(GPUError) -> GPUMemory
  /// What binds to a sparse buffer or a sparse image (one made with `ImageDescriptor.sparse`) cover: the range, and the page.
  func sparseRequirements(_ buffer: GPUMemory) throws(GPUError) -> SparseMemoryRequirements
  func sparseRequirements(_ image: GPUImage) throws(GPUError) -> SparseMemoryRequirements
  /// A sparse image's block shapes and mip tails, for each aspect.
  func sparseImageRequirements(_ image: GPUImage) throws(GPUError) -> [SparseImageRequirements]
  /// How a sparse image of the format, kind, samples and usage would be bound: one entry for each aspect, none where it can't be.
  func sparseImageFormats(_ format: PixelFormat, dimension: ImageDimension, samples: UInt32, usage: ImageUsage)
    -> [SparseImageFormatProperties]

  // Placed images (Placed.swift; `DeviceFeatures.placedImages`). A device without them keeps the defaults, which refuse.
  /// What a placed image (`ImageDescriptor.placed`) needs of its memory.
  func placedRequirements(_ image: GPUImage) throws(GPUError) -> PlacedRequirements
  /// Where a subresource of a placed image is, from the start of the image: valid before the image is placed.
  func placedLayout(_ image: GPUImage, aspect: ImageAspects, mip: UInt32, layer: UInt32) throws(GPUError) -> PlacedLayout
  /// Puts a placed image's texels in `memory` from `offset` (a multiple of the requirements' alignment, with room for their size). An image is placed once (`.invalid` again); two images placed at one offset share the bytes. The texels are the memory's: nothing is cleared.
  func place(_ image: GPUImage, in memory: GPUMemory, offset: Int) throws(GPUError)
}

extension GPUDevice {
  public var priority: GPUPriority { .medium }
  public var grantedPriorities: [GPUPriority] { [.medium] }
  public func requestPriority(_ priority: GPUPriority) throws(GPUError) {
    if priority != .medium { throw .unsupported("queue priorities") }
  }

  public func wait(_ value: UInt64, timeoutNanoseconds: UInt64) throws(GPUError) -> Bool { completed >= value }
  public func exportHandle(_ memory: GPUMemory) -> UInt64? { nil }
  public func exportHandle(_ image: GPUImage) -> UInt64? { nil }
  public func exportWindowHandle(_ image: GPUImage) -> (handle: UInt64, rowBytes: Int)? { nil }
  public func venusFrameCopy(bytes: Int) -> (any VenusFrameCopy)? { nil }
  public func timelineHandle() -> UInt64? { nil }

  public func writeTexelBuffer(_ index: UInt32, _ view: BufferView) throws(GPUError) { throw .unsupported("uniform texel buffers") }

  public func writeStorageTexelBuffer(_ index: UInt32, _ view: BufferView) throws(GPUError) {
    throw .unsupported("storage texel buffers")
  }

  public func writeTexture(_ index: UInt32, _ view: ImageView) throws(GPUError) {
    guard view.isWholeImage else { throw .unsupported("a texture view that isn't the whole image") }
    try writeTexture(index, view.image)
  }

  public func writeStorageImage(_ index: UInt32, _ view: ImageView) throws(GPUError) {
    guard view.isWholeImage else { throw .unsupported("a storage view that isn't the whole image") }
    try writeStorageImage(index, view.image)
  }

  public func makeComputePipeline(spirv: [UInt8], specialization: [SpecializationConstant]) throws(GPUError) -> GPUPipeline {
    guard specialization.isEmpty else { throw .unsupported("specialization constants") }
    return try makeComputePipeline(spirv: spirv)
  }

  /// The default is for a device whose subgroup size is one number it fixes (Mali): a requirement of that size is met by every
  /// pipeline it makes, and full subgroups by every workgroup that is a multiple of it, which the application guarantees.
  public func makeComputePipeline(spirv: [UInt8], specialization: [SpecializationConstant], subgroups: SubgroupRequirement) throws(GPUError) -> GPUPipeline {
    if let e = subgroups.check(limits: limits) { throw e }
    return try makeComputePipeline(spirv: spirv, specialization: specialization)
  }

  public func importHandle(_ vmo: UInt64, intent: MemoryIntent, bytes: Int) throws(GPUError) -> GPUMemory {
    throw .unsupported("importing a handle as memory")
  }

  public func importHandle(_ vmo: UInt64, as descriptor: ImageDescriptor, rowBytes: Int) throws(GPUError) -> GPUImage {
    throw .unsupported("importing a handle as an image")
  }

  /// Submits on the graphics queue and waits for it: the shape of a test and of a one-off upload.
  public func run(_ list: GPUCommandList, signal: UInt64) throws(GPUError) {
    try graphicsQueue.submit(list, wait: 0, signal: signal)
    try wait(signal)
  }
}

/// What a backend owes the contract's checks at the top of `submit`: the list's rules, and the timeline's.
public struct TimelineRule {
  public private(set) var lastSignalled: UInt64 = 0
  public init() {}

  /// The error, if `signal` doesn't go up or `wait` is for a value nothing has signalled.
  public func check(wait: UInt64, signal: UInt64) -> GPUError? {
    if signal == 0 || signal <= lastSignalled { return .invalid("a signal of \(signal) after \(lastSignalled)") }
    if wait > lastSignalled { return .invalid("a wait for \(wait), which nothing has signalled (\(lastSignalled) is the last)") }
    return nil
  }

  /// `check`, and if it passes, records `signal` as the last.
  public mutating func accept(wait: UInt64, signal: UInt64) -> GPUError? {
    if let e = check(wait: wait, signal: signal) { return e }
    lastSignalled = signal
    return nil
  }
}
