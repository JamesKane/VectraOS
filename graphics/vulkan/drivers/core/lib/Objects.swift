// SPDX-License-Identifier: BSD-3-Clause

// The objects behind the layer's handles (D174 step 5). Every handle points at 16 bytes: the loader's word
// (ICD_LOADER_MAGIC until the loader puts its dispatch table there; 0 in non-dispatchable objects), then the
// object, retained. The objects are Swift classes; the core is Swift, and everything the layer keeps is a value
// or a class of its own, never a pointer into the application's structures.

import GPUCore
import TDVulkan
import VulkanLowering

/// The hooks whoever links the layer sets, once, before the loader creates an instance.
public enum CoreDriver {
  /// Makes the device the layer runs on (the registry's: `MaliDevice` on the board, `VulkanDevice` over Venus
  /// under QEMU). Called by `vkCreateInstance`; an instance fails with `VK_ERROR_INCOMPATIBLE_DRIVER` where it is
  /// nil or throws.
  nonisolated(unsafe) public static var device: (() throws(GPUError) -> any GPUDevice)?
  /// The lowering `vkCreate*Pipelines` runs each stage through: `lower` unless a test gives another.
  nonisolated(unsafe) public static var lowering:
    (([UInt32], ShaderStage, String, LoweringLayout, [SpecConstant]) throws(LoweringError) -> [UInt32]) = {
      (s, st, e, l, c) throws(LoweringError) in
      try lower(spirv: s, stage: st, entryPoint: e, layout: l, specialization: c)
    }
  /// Where the layer says why it refused something (the debug message that names a feature).
  nonisolated(unsafe) public static var message: ((String) -> Void)?
  /// The desktop's windows, which VK_KHR_surface and VK_KHR_swapchain present to (VK_VECTRA_window_surface opens one). Nil: the
  /// layer has no presentation, and says so in its extensions.
  nonisolated(unsafe) public static var windowSystem: (any WindowSystem)?
}

/// VK_ERROR_INVALID_SHADER_NV (the extension is not in the header): a shader the lowering or the core would not take.
let vkErrorInvalidShader = VkResult(rawValue: -1000012000)

func say(_ s: String) { unsafe CoreDriver.message?(s) }

class CoreObject {
  /// The application's private data for this object (VK_EXT_private_data), by slot; under `privateDataGate`.
  var privateData: [(slot: UInt64, type: UInt32, value: UInt64)] = []
}

enum Handle {
  static let loaderMagic: UInt64 = 0x01CD_C0DE

  static func make(_ o: CoreObject, dispatchable: Bool = false) -> OpaquePointer {
    let p = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 8)
    unsafe p.storeBytes(of: dispatchable ? loaderMagic : 0, as: UInt64.self)
    unsafe p.storeBytes(of: UInt(bitPattern: Unmanaged.passRetained(o).toOpaque()), toByteOffset: 8, as: UInt.self)
    return OpaquePointer(p)
  }

  /// The object a handle names (not retained for the caller), if it is a `T`.
  static func get<T: CoreObject>(_ h: OpaquePointer?, _ type: T.Type) -> T? {
    guard let h = unsafe h else { return nil }
    let s = unsafe UnsafeRawPointer(h).load(fromByteOffset: 8, as: UInt.self)
    guard let p = unsafe UnsafeRawPointer(bitPattern: s) else { return nil }
    return unsafe Unmanaged<CoreObject>.fromOpaque(p).takeUnretainedValue() as? T
  }

  /// Frees a handle and drops its hold on the object.
  static func destroy(_ h: OpaquePointer?) {
    guard let h = unsafe h else { return }
    let p = unsafe UnsafeMutableRawPointer(h)
    let s = unsafe p.load(fromByteOffset: 8, as: UInt.self)
    if let o = unsafe UnsafeRawPointer(bitPattern: s) { unsafe Unmanaged<CoreObject>.fromOpaque(o).release() }
    unsafe p.deallocate()
  }
}

/// A core call's error as the Vulkan result for it.
func vkResult(_ e: GPUError) -> VkResult {
  switch e {
  case .unsupported(let why):
    say("unsupported: \(why)")
    return VK_ERROR_FEATURE_NOT_PRESENT
  case .invalid(let why):
    say("invalid: \(why)")
    return VK_ERROR_UNKNOWN
  case .outOfMemory(let why):
    say("out of memory: \(why)")
    return VK_ERROR_OUT_OF_DEVICE_MEMORY
  case .failed(let what, _):
    if e.isNotPermitted { return VK_ERROR_NOT_PERMITTED }
    say("failed: \(what)")
    return VK_ERROR_UNKNOWN
  case .noDevice, .noLoader: return VK_ERROR_INITIALIZATION_FAILED
  case .lost: return VK_ERROR_DEVICE_LOST
  }
}

func vkResult(_ e: LoweringError) -> VkResult {
  switch e {
  case .unsupported(let why):
    say("unsupported: \(why)")
    return VK_ERROR_FEATURE_NOT_PRESENT
  case .invalid(let why), .malformed(let why):
    say("invalid shader: \(why)")
    return vkErrorInvalidShader
  }
}

// MARK: Instance, physical device, device, queue

@safe final class InstanceObject: CoreObject {
  let gpu: any GPUDevice
  var physicalHandle: OpaquePointer?
  init(gpu: any GPUDevice) { self.gpu = gpu }
}

final class PhysicalDeviceObject: CoreObject {
  let core: SharedCore
  var gpu: any GPUDevice { core.gpu }
  init(gpu: any GPUDevice) { self.core = SharedCore(gpu) }
}

/// The kinds of slot the core's heap has.
enum SlotKind: Int, CaseIterable {
  case texture, sampler, storageImage, texel, storageTexel
}

/// What the devices made from one instance share: the core's device has one heap and one timeline, so the heap's slots and the
/// timeline's next value are given out here, under a lock.
final class SharedCore {
  let gpu: any GPUDevice
  /// Held over the slot tables.
  private let slotGate = DeviceGate()
  /// Held from a value's choice until the submission that signals it has been taken.
  let submitGate = DeviceGate()
  /// The highest timeline value any device's submissions signal (under `submitGate`).
  var lastSubmitted: UInt64 = 0
  private var slots: [[Bool]]

  init(_ gpu: any GPUDevice) {
    self.gpu = gpu
    let l = gpu.limits
    slots = [l.heapTextures, l.heapSamplers, l.heapStorageImages, l.heapTexelBuffers, l.heapStorageTexelBuffers]
      .map { [Bool](repeating: false, count: Int($0)) }
  }

  func take(_ kind: SlotKind) -> UInt32? {
    slotGate.run {
      for i in slots[kind.rawValue].indices where !slots[kind.rawValue][i] {
        slots[kind.rawValue][i] = true
        return UInt32(i)
      }
      return nil
    }
  }

  func give(_ kind: SlotKind, _ slot: UInt32) {
    slotGate.run { slots[kind.rawValue][Int(slot)] = false }
  }
}

final class QueueObject: CoreObject {
  let device: DeviceObject
  init(device: DeviceObject) { self.device = device }
}

/// A submission's command buffer, kept while the timeline has not reached its value.
struct InFlight {
  var value: UInt64
  var buffer: CommandBufferObject
}

@safe final class DeviceObject: CoreObject {
  let core: SharedCore
  var gpu: any GPUDevice { core.gpu }
  var queueHandle: OpaquePointer?
  /// The highest timeline value this device's submissions signal.
  var lastSubmitted: UInt64 = 0
  var inFlight: [InFlight] = []
  /// Arena chunks to free once the timeline reaches their value.
  var retired: [(value: UInt64, memory: GPUMemory)] = []
  /// Images of the layer's own to destroy likewise.
  var retiredImages: [(value: UInt64, image: GPUImage)] = []
  /// Holds the tables below and the lists of work in flight: any thread may create, destroy or look at the device's objects.
  let state = DeviceGate()
  /// The images bound to memory, where one that is bound the same, and made alike, shares its core image (`bindImage`).
  var boundImages: [ImageObject] = []

  init(core: SharedCore) { self.core = core }

  /// The extensions the device was made with: the commands of the others are not given out by vkGetDeviceProcAddr.
  var enabledExtensions: [String] = []

  var features: DeviceFeatures { gpu.limits.features }

  /// The device was made with robustBufferAccess: its pipelines are lowered with every buffer access bounded, and its root
  /// blocks carry the scratch address and the vertex buffers' ranges (RootBlock.robustSize).
  var robustBufferAccess = false
  /// The device was made with robustImageAccess: its pipelines' fetches are checked against the image's size.
  var robustImageAccess = false
  /// The memory a bounded access past its buffer is sent to (RootBlock.scratchOffset), made when the first root block needs it.
  private var scratch: GPUMemory?

  /// The scratch memory's address: `RootBlock.scratchBytes` of zeros, then as many that shaders write; nil if there is no
  /// memory for it.
  func scratchAddress() -> UInt64? {
    if let scratch { return scratch.address }
    do throws(GPUError) {
      let m = try gpu.allocate(.upload, bytes: 2 * RootBlock.scratchBytes)
      guard let p = unsafe m.pointer else {
        gpu.free(m)
        return nil
      }
      unsafe p.initializeMemory(as: UInt8.self, repeating: 0, count: 2 * RootBlock.scratchBytes)
      scratch = m
      return m.address
    } catch {
      return nil
    }
  }

  /// Gives the scratch memory back, with the device.
  func releaseScratch() {
    if let scratch { gpu.free(scratch) }
    scratch = nil
  }

  /// Submits with the timeline's next value, which `body` is given: the value counts only if the submission was taken.
  func submitNext(_ body: (UInt64) throws(GPUError) -> Void) throws(GPUError) -> UInt64 {
    try core.submitGate.call { () throws(GPUError) -> UInt64 in
      let signal = max(core.lastSubmitted, core.gpu.completed) + 1
      try body(signal)
      core.lastSubmitted = signal
      state.run { lastSubmitted = max(lastSubmitted, signal) }
      return signal
    }
  }

  /// Frees the arena memory the timeline has passed; the command buffers that held it let go.
  func retire() {
    let done = gpu.completed
    // The memory is freed after the lists are let go of, outside the lock.
    var freed: [GPUMemory] = []
    var released: [InFlight] = []
    var images: [GPUImage] = []
    state.run {
      retiredImages.removeAll { r in
        if r.value <= done { images.append(r.image) }
        return r.value <= done
      }
      var i = 0
      while i < retired.count {
        if retired[i].value <= done {
          freed.append(retired[i].memory)
          retired.remove(at: i)
        } else {
          i += 1
        }
      }
      i = 0
      while i < inFlight.count {
        if inFlight[i].value <= done {
          released.append(inFlight[i])
          inFlight.remove(at: i)
        } else {
          i += 1
        }
      }
    }
    for m in freed { gpu.free(m) }
    for i in images { gpu.destroy(i) }
    released.removeAll()
  }

  /// Arena chunks to free once the timeline reaches `value`.
  func retireChunks(_ value: UInt64, _ chunks: [GPUMemory]) {
    state.run { for c in chunks { retired.append((value, c)) } }
  }

  /// Images to destroy once the timeline reaches `value`.
  func retireImages(_ value: UInt64, _ images: [GPUImage]) {
    state.run { for i in images { retiredImages.append((value, i)) } }
  }

  /// A submission's lists, in flight until the timeline reaches `signal`.
  func noteSubmitted(_ signal: UInt64, _ buffers: [CommandBufferObject]) {
    state.run {
      for b in buffers { inFlight.append(InFlight(value: signal, buffer: b)) }
    }
  }

  /// Waits for everything submitted, and retires.
  func waitIdle() -> VkResult {
    if lastSubmitted > 0 {
      do throws(GPUError) { try gpu.wait(lastSubmitted) } catch { return vkResult(error) }
    }
    retire()
    return VK_SUCCESS
  }

  func takeSlot(_ kind: SlotKind) -> UInt32? { core.take(kind) }

  /// Gives a slot back.
  func giveSlot(_ kind: SlotKind, _ slot: UInt32) { core.give(kind, slot) }
}
