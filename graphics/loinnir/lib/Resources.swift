// SPDX-License-Identifier: BSD-3-Clause

// Loinnir's resources (sdk.md §5): memory reached by GPU address, and
// textures as indices into one global bindless heap. There are no vertex
// buffers or descriptor sets to manage: a draw gets one root pointer, and
// shaders read everything else through it.

import GPUCore

/// Where an allocation lives.
public enum MemoryKind: Sendable {
  /// CPU-written, GPU-read: per-frame data, uploads.
  case upload
  /// GPU-only: the fastest for the GPU.
  case device
  /// GPU-written, CPU-read: results to inspect.
  case readback
  /// Memory another process may be given (`exportVMO`), which no other kind may.
  case shared

  var core: MemoryIntent {
    switch self {
    case .upload: .upload
    case .device: .device
    case .readback: .readback
    case .shared: .shared
    }
  }
}

/// GPU memory, with its address for shaders and, where the CPU can map it,
/// a pointer.
@safe public struct GPUAllocation: @unchecked Sendable {
  public let address: UInt64
  public let pointer: UnsafeMutableRawPointer?
  public let size: Int
  let memory: GPUMemory

  init(_ memory: GPUMemory) {
    address = memory.address
    unsafe pointer = unsafe memory.pointer
    size = memory.size
    self.memory = memory
  }
}

public enum TextureFormat: Sendable {
  case rgba8, bgra8, r8
  /// bgra8 whose bytes are sRGB: sampled and blended in light (D110).
  case bgra8srgb

  var core: PixelFormat {
    switch self {
    case .rgba8: .rgba8
    case .bgra8: .bgra8
    case .bgra8srgb: .bgra8srgb
    case .r8: .r8
    }
  }
  var bytesPerPixel: Int { self == .r8 ? 1 : 4 }
}

/// A texture, by handle: its place in Loinnir's table and the generation that place was made for, so a copy kept past
/// `free` names nothing (a call on it is refused, and the next texture in the place is not touched). A texture a shader
/// samples also has a place in the heap, `heapIndex`; one made with `sampled: false` has none.
public struct Texture: Hashable, Sendable {
  let table: UInt32
  let generation: UInt32
  let heapSlot: UInt32
  public let width: Int32
  public let height: Int32
  public let format: TextureFormat

  static let noHeapSlot = UInt32.max

  /// Whether it has a place in the heap (`sampled: true`).
  public var isSampled: Bool { heapSlot != Self.noHeapSlot }

  /// How a shader names it: its place in the heap. Only a sampled texture has one.
  public var heapIndex: UInt32 {
    precondition(isSampled, "a texture made with sampled: false has no heap index")
    return heapSlot
  }
}

extension Loinnir {
  /// Frees a texture once the GPU is past the work submitted so far; its heap index (if it has one) can then be
  /// another's. A handle already freed, or another Loinnir's, frees nothing and gives false.
  @discardableResult
  public func free(_ texture: Texture) -> Bool {
    checkThread()
    guard let entry = textures.remove(texture) else { return false }
    core.destroy(entry.image)
    if entry.heapSlot != Texture.noHeapSlot { retiredSlots.append((timelineValue, entry.heapSlot)) }
    reclaim()
    return true
  }

  /// Frees memory once the GPU is past the work submitted so far.
  public func free(_ allocation: GPUAllocation) {
    core.free(allocation.memory)
    reclaim()
  }

  /// `bytes` of memory of `kind`, with its GPU address.
  public func alloc(_ kind: MemoryKind, bytes: Int) throws(LoinnirError) -> GPUAllocation {
    checkThread()
    do { return GPUAllocation(try core.allocate(kind.core, bytes: bytes)) } catch { throw LoinnirError(error) }
  }

  /// A texture of `format`, in the heap. With `renderTarget`, it can also
  /// be rendered into (`render(to: .texture(t))`). `sampled: false` makes one a shader never reads
  /// (a target to draw into and copy out of): it has no heap slot, and a GPU whose driver can't sample yet
  /// still makes it.
  public func texture(_ format: TextureFormat, width: Int32, height: Int32, renderTarget: Bool = false,
                      sampled: Bool = true, scanout: Bool = false) throws(LoinnirError) -> Texture {
    checkThread()
    if sampled && !core.limits.features.sampledImages {
      throw .unsupported("\(core.name)'s driver (\(core.backend)) has no sampled images yet")
    }
    var usage: ImageUsage = .copySource | .copyDestination
    if sampled { usage = usage | .sampled }
    if renderTarget { usage = usage | .renderTarget }
    // A target that is drawn into and copied out of (no shader reads it) is never copied into: a driver may then map it
    // for the CPU to read, and keep its cache in step.
    if renderTarget && !sampled { usage = .copySource | .renderTarget }
    // One a display shows as it is (a render target that is never sampled): `exportVMO` gives the display its pages.
    if scanout {
      guard renderTarget && !sampled else { throw .unsupported("a scanout texture is a render target that is never sampled") }
      usage = usage | .scanout
    }
    let image: GPUImage
    do { image = try core.makeImage(ImageDescriptor(format: format.core, width: width, height: height, usage: usage)) } catch {
      throw LoinnirError(error)
    }
    reclaim()
    return try register(image, format: format, sampled: sampled)
  }

  /// A texture over another process's image of `width` by `height` pixels of `format`'s size, `stride` pixels from one row to the next
  /// (a window's, `GPUDevice.exportWindowHandle`): sampled where it lies, never copied. `vmo` stays the caller's (the device maps its own
  /// reference to the pages); `.unsupported` where the device can't import (`DeviceFeatures.importHandle`). `free(_:)`
  /// lets the pages go.
  public func importTexture(_ vmo: UInt64, format: TextureFormat, width: Int32, height: Int32, stride: Int32) throws(LoinnirError)
    -> Texture
  {
    checkThread()
    guard core.limits.features.importHandle, core.limits.features.sampledImages else {
      throw .unsupported("\(core.name)'s driver (\(core.backend)) can't sample another process's image")
    }
    return try importImage(vmo, format: format, width: width, height: height, stride: stride, usage: .sampled)
  }

  private func importImage(_ vmo: UInt64, format: TextureFormat, width: Int32, height: Int32, stride: Int32, usage: ImageUsage)
    throws(LoinnirError) -> Texture
  {
    guard width > 0, height > 0, stride >= width else {
      throw .unsupported("an image of \(width) by \(height) pixels with rows \(stride) pixels apart")
    }
    let rowBytes = Int(stride) * format.bytesPerPixel
    let needed = rowBytes * Int(height - 1) + Int(width) * format.bytesPerPixel
    if let have = loinnirVmoSize(vmo), have < needed {
      throw .unsupported("an image of \(needed) bytes in a VMO of \(have)")
    }
    let image: GPUImage
    let d = ImageDescriptor(format: format.core, width: width, height: height, usage: usage)
    do { image = try core.importHandle(vmo, as: d, rowBytes: rowBytes) } catch { throw LoinnirError(error) }
    reclaim()
    return try register(image, format: format, sampled: usage.contains(.sampled))
  }

  /// A render target over another process's image, as `importTexture` has one to sample: a display's (`DisplayDevice`'s
  /// `makeImage`), which is shown as it was drawn. No shader reads it, so it has no heap slot, and it can be copied out of.
  /// `vmo` stays the caller's.
  public func importTarget(_ vmo: UInt64, format: TextureFormat, width: Int32, height: Int32, stride: Int32) throws(LoinnirError)
    -> Texture
  {
    checkThread()
    guard core.limits.features.importHandle else {
      throw .unsupported("\(core.name)'s driver (\(core.backend)) can't draw into another process's image")
    }
    return try importImage(vmo, format: format, width: width, height: height, stride: stride, usage: .copySource | .renderTarget)
  }

  /// Puts a made image in the table, and in the heap if it is sampled; the image is destroyed if that fails.
  private func register(_ image: GPUImage, format: TextureFormat, sampled: Bool) throws(LoinnirError) -> Texture {
    var heapSlot = Texture.noHeapSlot
    if sampled {
      let slot = takeSlot()
      guard slot < core.limits.heapTextures else {
        freeSlots.append(slot)
        core.destroy(image)
        throw .outOfMemory("the texture heap is full")
      }
      do { try core.writeTexture(slot, image) } catch {
        freeSlots.append(slot)
        core.destroy(image)
        throw LoinnirError(error)
      }
      heapSlot = slot
    }
    let (table, generation) = textures.insert(image, heapSlot: heapSlot)
    return Texture(table: table, generation: generation, heapSlot: heapSlot, width: image.width, height: image.height,
                   format: format)
  }

  /// A texture over an image the core made elsewhere (a window's present image, `GPUDevice.makePresentImage`): one a pass
  /// draws into and nothing samples, so with no heap slot. `free(_:)` destroys the image with it.
  func adopt(_ image: GPUImage, format: TextureFormat) -> Texture {
    let (table, generation) = textures.insert(image, heapSlot: Texture.noHeapSlot)
    return Texture(table: table, generation: generation, heapSlot: Texture.noHeapSlot, width: image.width,
                   height: image.height, format: format)
  }

  func takeSlot() -> UInt32 {
    if let reused = freeSlots.popLast() { return reused }
    defer { nextSlot += 1 }
    return nextSlot
  }
}
