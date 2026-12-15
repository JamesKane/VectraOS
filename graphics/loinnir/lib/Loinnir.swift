// SPDX-License-Identifier: BSD-3-Clause

// Loinnir (sdk.md §5): the SDK's GPU library, in the "No Graphics API" style,
// over the core (D174 section 5; graphics/core, gpucore(2)). One device and
// queue, one bindless texture heap, one pipeline layout (the heap plus a root
// pointer per draw), memory by GPU address, and a 64-bit timeline for every
// submission. Which GPU driver is under it is the platform's choice: Vulkan
// (Venus under QEMU, a host's own) or a native driver such as Mali's.
//
//   let gpu = try Loinnir.open(window: win)
//   let verts = try gpu.alloc(.upload, bytes: 64 << 10)
//   let pso = try gpu.pipeline(vertex: vs, fragment: fs, target: .bgra8)
//   if let target = try gpu.frame(&loop, config) {
//     var cmd = try gpu.commands()
//     cmd.render(to: target, clear: (0, 0, 0, 1)) { r in r.draw(pso, root: verts.address, vertices: 3) }
//     try gpu.present(&loop, config, after: try gpu.submit(cmd))
//   }

import GPUCore

@safe public final class Loinnir {
  public let gpu: GPUContext
  let core: any GPUDevice
  public private(set) var timelineValue: UInt64 = 0
  var textures = TextureTable()
  /// Heap slots: the next never used, and those freed, each reusable once the GPU is past the work submitted
  /// when it was freed.
  var nextSlot: UInt32 = 0
  var freeSlots: [UInt32] = []
  var retiredSlots: [(value: UInt64, slot: UInt32)] = []

  /// How frames reach a window, if there is one (the backend's: native/Present.swift).
  var presentation: (any LoinnirPresentation)?

  /// The thread that made it (`checkThread`).
  let ownerThread: UInt = loinnirThreadID()

  /// A GPU with no window, for offscreen work and tests.
  public static func headless() throws(LoinnirError) -> Loinnir {
    try Loinnir(gpu: try GPUContext())
  }

  init(gpu: GPUContext) throws(LoinnirError) {
    self.gpu = gpu
    core = gpu.core
    // The heap's one sampler: linear, clamped to the edge.
    if core.limits.features.sampledImages {
      do { try core.writeSampler(0, SamplerDescriptor(filter: .linear, addressMode: .clampToEdge)) } catch {
        throw LoinnirError(error)
      }
    }
  }

  deinit {
    try? core.wait(timelineValue)
    presentation?.releaseFrames(core)
    presentation = nil
    for t in textures.all { core.destroy(t) }
  }

  /// One thread for each instance: every call is the one that made it, or one it handed the instance to whole. Not
  /// locked (no call takes a lock); a debug build stops a call from another thread.
  func checkThread() { assert(loinnirThreadID() == ownerThread, "Loinnir is for one thread; this call is from another") }

  // MARK: Pipelines

  /// A graphics pipeline from SPIR-V: vertex and fragment shaders reading their inputs through the root pointer
  /// and the heap, drawing triangles into one color target with alpha blending.
  public func pipeline(vertex: [UInt8], fragment: [UInt8], target: TextureFormat) throws(LoinnirError) -> Pipeline {
    checkThread()
    guard vertex.count % 4 == 0, vertex.count >= 20 else { throw .unsupported("not SPIR-V (\(vertex.count) bytes)") }
    guard fragment.count % 4 == 0, fragment.count >= 20 else { throw .unsupported("not SPIR-V (\(fragment.count) bytes)") }
    do {
      let p = try core.makeGraphicsPipeline(
        GraphicsPipelineDescriptor(vertex: vertex, fragment: fragment, colorFormats: [target.core], blend: .alpha))
      return Pipeline(core: p)
    } catch {
      throw LoinnirError(error)
    }
  }

  // MARK: Commands and the timeline

  /// A command list to record into.
  public func commands() throws(LoinnirError) -> CommandList {
    checkThread()
    reclaim()
    return CommandList(owner: self)
  }

  /// Submits a recorded list. The GPU signals the returned timeline value when it's done.
  @discardableResult
  public func submit(_ list: consuming CommandList) throws(LoinnirError) -> UInt64 {
    checkThread()
    let recorded = list.core
    let value = timelineValue + 1
    do {
      try core.graphicsQueue.submit(recorded, wait: 0, signal: value)
    } catch {
      // A list that failed on the GPU has still used its value (the core raises the timeline for it, so waiting
      // for it ends): the next submission goes past it. One the core refused before running it has not.
      if core.completed >= value { timelineValue = value }
      throw LoinnirError(error)
    }
    timelineValue = value
    return value
  }

  /// Waits until the GPU has reached `value` on the timeline.
  public func wait(_ value: UInt64) throws(LoinnirError) {
    checkThread()
    do { try core.wait(value) } catch { throw LoinnirError(error) }
    reclaim()
  }

  /// The timeline value the GPU has finished.
  public var completed: UInt64 { core.completed }

  /// Hands heap slots back that the GPU is done with.
  func reclaim() {
    let done = core.completed
    retiredSlots.removeAll { r in
      guard r.value <= done else { return false }
      freeSlots.append(r.slot)
      return true
    }
  }
}

/// The textures, by table place and generation (an array: tier 0 has no hashed collections). A place freed is reused by
/// the next texture, with its generation one higher, so a handle to the old one no longer finds anything.
struct TextureTable {
  struct Entry {
    var image: GPUImage?
    var generation: UInt32 = 1
    var heapSlot = Texture.noHeapSlot
  }
  var entries: [Entry] = []
  var freePlaces: [UInt32] = []

  mutating func insert(_ image: GPUImage, heapSlot: UInt32) -> (table: UInt32, generation: UInt32) {
    let place: UInt32
    if let reused = freePlaces.popLast() {
      place = reused
    } else {
      place = UInt32(entries.count)
      entries.append(Entry())
    }
    entries[Int(place)].image = image
    entries[Int(place)].heapSlot = heapSlot
    return (place, entries[Int(place)].generation)
  }

  /// The image `texture` names, if it is still the one its place holds.
  func image(_ texture: Texture) -> GPUImage? {
    let place = Int(texture.table)
    guard place < entries.count, entries[place].generation == texture.generation else { return nil }
    return entries[place].image
  }

  /// Takes `texture` out of the table: its image and heap slot, or nil for a handle that names nothing.
  mutating func remove(_ texture: Texture) -> (image: GPUImage, heapSlot: UInt32)? {
    guard let image = image(texture) else { return nil }
    let place = Int(texture.table)
    let slot = entries[place].heapSlot
    entries[place].image = nil
    entries[place].generation &+= 1
    freePlaces.append(texture.table)
    return (image, slot)
  }

  var all: [GPUImage] { entries.compactMap { $0.image } }
}

/// A window's presentation, as a backend does it.
protocol LoinnirPresentation: AnyObject {
  /// Gives back what the presentation holds of the device's, once the GPU is done with it (the Loinnir is going).
  func releaseFrames(_ core: any GPUDevice)
}

/// A compiled pipeline.
@safe public struct Pipeline: @unchecked Sendable {
  let core: GPUPipeline
}

/// An image Loinnir owns, as an opaque handle outside Loinnir (a window's backbuffer is one).
@safe public final class ImageRecord {
  let image: GPUImage
  init(image: GPUImage) { self.image = image }
}

/// What a render pass draws into.
public enum RenderTarget {
  case texture(Texture)
  /// The window's image for this frame (from `frame`).
  case backbuffer(ImageRecord)
}
