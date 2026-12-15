// SPDX-License-Identifier: BSD-3-Clause

// Memory, buffers, images, views and samplers (D174 step 5, part 3). A `VkBuffer` is its memory plus an offset; a
// `VkImage` is a core image made at `vkCreateImage`, and binding memory to it records nothing (a LINEAR image is a placed image,
// and binding puts it in the memory); a view or a sampler
// that the heap reaches takes its slot when it is made. A sparse buffer is the core's sparse buffer, made with the
// `VkBuffer`, and a sparse image the core's sparse image; their pages are bound by `vkQueueBindSparse` (Sync.swift).

import GPUCore
import TDVulkan

// MARK: Memory

final class MemoryObject: CoreObject {
  let gpu: GPUMemory
  let type: UInt32
  let device: DeviceObject
  init(gpu: GPUMemory, type: UInt32, device: DeviceObject) {
    self.gpu = gpu
    self.type = type
    self.device = device
  }
}

func core_vkAllocateMemory(_ device: VkDevice?, _ pAllocateInfo: UnsafePointer<VkMemoryAllocateInfo>?,
                           _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                           _ pMemory: UnsafeMutablePointer<VkDeviceMemory?>?) -> VkResult
{
  guard let d = unsafe Handle.get(device, DeviceObject.self), let info = unsafe pAllocateInfo, let pMemory = unsafe pMemory else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let type = unsafe info.pointee.memoryTypeIndex
  guard let intent = MemoryTypes.intent(type) else { return VK_ERROR_FEATURE_NOT_PRESENT }
  let size = unsafe Int(info.pointee.allocationSize)
  guard size > 0 else { return VK_ERROR_OUT_OF_DEVICE_MEMORY }
  do throws(GPUError) {
    let m = try d.gpu.allocate(intent, bytes: size)
    unsafe pMemory.pointee = Handle.make(MemoryObject(gpu: m, type: type, device: d))
  } catch { return vkResult(error) }
  return VK_SUCCESS
}

func core_vkFreeMemory(_ device: VkDevice?, _ memory: VkDeviceMemory?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let m = unsafe Handle.get(memory, MemoryObject.self) else { return }
  m.device.gpu.free(m.gpu)
  unsafe Handle.destroy(memory)
}

func core_vkMapMemory(_ device: VkDevice?, _ memory: VkDeviceMemory?, _ offset: VkDeviceSize, _ size: VkDeviceSize,
                      _ flags: VkMemoryMapFlags, _ ppData: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> VkResult
{
  guard let m = unsafe Handle.get(memory, MemoryObject.self), let pp = unsafe ppData else { return VK_ERROR_MEMORY_MAP_FAILED }
  guard let base = unsafe m.gpu.pointer, offset < UInt64(m.gpu.size) else { return VK_ERROR_MEMORY_MAP_FAILED }
  unsafe pp.pointee = unsafe base + Int(offset)
  return VK_SUCCESS
}

func core_vkUnmapMemory(_ device: VkDevice?, _ memory: VkDeviceMemory?) {}

/// Host-visible memory is coherent, so flushing and invalidating have nothing to do.
func core_vkFlushMappedMemoryRanges(_ device: VkDevice?, _ memoryRangeCount: UInt32,
                                    _ pMemoryRanges: UnsafePointer<VkMappedMemoryRange>?) -> VkResult { VK_SUCCESS }

func core_vkInvalidateMappedMemoryRanges(_ device: VkDevice?, _ memoryRangeCount: UInt32,
                                         _ pMemoryRanges: UnsafePointer<VkMappedMemoryRange>?) -> VkResult { VK_SUCCESS }

// MARK: Buffers

final class BufferObject: CoreObject {
  let size: UInt64
  let usage: UInt32
  var memory: MemoryObject?
  var offset: UInt64 = 0
  /// A sparse buffer's own range of addresses (the core's sparse buffer), and the device that made it.
  var sparse: GPUMemory?
  var device: DeviceObject?
  init(size: UInt64, usage: UInt32) {
    self.size = size
    self.usage = usage
  }

  deinit {
    if let sparse, let device { device.gpu.free(sparse) }
  }

  /// The buffer's bytes' GPU address, once memory is bound (a sparse buffer's from the start).
  var address: UInt64? { place.map { $0.memory.address + UInt64($0.offset) } }
  /// The core's memory for the buffer, and where in it the buffer starts.
  var place: (memory: GPUMemory, offset: Int)? {
    if let sparse { return (sparse, 0) }
    return memory.map { ($0.gpu, Int(offset)) }
  }
}

/// The core's sparse flags for Vulkan's create flags (the three sparse bits), or nil for none.
func sparseFlags(_ flags: UInt32, binding: UInt32, residency: UInt32, aliased: UInt32) -> SparseFlags? {
  guard flags & (binding | residency | aliased) != 0 else { return nil }
  var f = SparseFlags()
  if flags & binding != 0 { f = f | .binding }
  if flags & residency != 0 { f = f | .residency }
  if flags & aliased != 0 { f = f | .aliased }
  return f
}

func core_vkCreateBuffer(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkBufferCreateInfo>?,
                         _ pAllocator: UnsafePointer<VkAllocationCallbacks>?, _ pBuffer: UnsafeMutablePointer<VkBuffer?>?) -> VkResult
{
  guard let d = unsafe Handle.get(device, DeviceObject.self), let info = unsafe pCreateInfo, let pBuffer = unsafe pBuffer else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let flags = unsafe info.pointee.flags
  let binding = VK_BUFFER_CREATE_SPARSE_BINDING_BIT.rawValue
  let residency = VK_BUFFER_CREATE_SPARSE_RESIDENCY_BIT.rawValue
  let aliased = VK_BUFFER_CREATE_SPARSE_ALIASED_BIT.rawValue
  // Buffers with their own address capture, or protected ones, aren't there.
  if flags & ~(binding | residency | aliased) != 0 { return VK_ERROR_FEATURE_NOT_PRESENT }
  // A size past the heap (a sparse buffer's: past the sparse address space) is out of memory, as the specification allows.
  if unsafe info.pointee.size > (flags & binding != 0 ? (d.gpu.limits.sparseAddressSpaceSize > 0 ? d.gpu.limits.sparseAddressSpaceSize : ~0) : maxBufferSize) { return VK_ERROR_OUT_OF_DEVICE_MEMORY }
  let buffer = BufferObject(size: unsafe info.pointee.size, usage: unsafe info.pointee.usage)
  if let sparse = sparseFlags(flags, binding: binding, residency: residency, aliased: aliased) {
    do throws(GPUError) {
      buffer.sparse = try d.gpu.makeSparseBuffer(bytes: Int(clamping: buffer.size), flags: sparse)
      buffer.device = d
    } catch {
      // A device without sparse resources refuses it; otherwise vkCreateBuffer has no failure but memory, so a sparse
      // range the core could not reserve (the board's kernel refused a binding of near 4 GiB) is out of device memory.
      if case .unsupported = error { return vkResult(error) }
      return VK_ERROR_OUT_OF_DEVICE_MEMORY
    }
  }
  unsafe pBuffer.pointee = Handle.make(buffer)
  return VK_SUCCESS
}

func core_vkDestroyBuffer(_ device: VkDevice?, _ buffer: VkBuffer?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  unsafe Handle.destroy(buffer)
}

func bufferRequirements(_ b: BufferObject) -> VkMemoryRequirements {
  // A sparse buffer: the core's page, and the device's own memory, which its pages are bound from.
  if let sparse = b.sparse, let d = b.device, let need = try? d.gpu.sparseRequirements(sparse) {
    let page = UInt64(max(need.pageBytes, 1))
    return VkMemoryRequirements(size: (UInt64(need.size) + page - 1) / page * page, alignment: page,
                                memoryTypeBits: 1 << MemoryTypes.device)
  }
  return VkMemoryRequirements(size: (b.size &+ 63) & ~63, alignment: 64, memoryTypeBits: MemoryTypes.allBits)
}

func core_vkGetBufferMemoryRequirements(_ device: VkDevice?, _ buffer: VkBuffer?,
                                        _ pMemoryRequirements: UnsafeMutablePointer<VkMemoryRequirements>?)
{
  guard let b = unsafe Handle.get(buffer, BufferObject.self) else { return }
  unsafe pMemoryRequirements?.pointee = bufferRequirements(b)
}

func core_vkGetBufferMemoryRequirements2(_ device: VkDevice?, _ pInfo: UnsafePointer<VkBufferMemoryRequirementsInfo2>?,
                                         _ pMemoryRequirements: UnsafeMutablePointer<VkMemoryRequirements2>?)
{
  guard let i = unsafe pInfo, let b = unsafe Handle.get(i.pointee.buffer, BufferObject.self) else { return }
  unsafe pMemoryRequirements?.pointee.memoryRequirements = bufferRequirements(b)
  unsafe fillDedicatedRequirements(pMemoryRequirements?.pointee.pNext)
}

func bindBuffer(_ buffer: VkBuffer?, _ memory: VkDeviceMemory?, _ offset: UInt64) -> VkResult {
  guard let b = unsafe Handle.get(buffer, BufferObject.self), let m = unsafe Handle.get(memory, MemoryObject.self) else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  // A sparse buffer's pages are bound by the queue, never here.
  if b.sparse != nil { return VK_ERROR_INITIALIZATION_FAILED }
  if offset + b.size > UInt64(m.gpu.size) { return VK_ERROR_OUT_OF_DEVICE_MEMORY }
  b.memory = m
  b.offset = offset
  return VK_SUCCESS
}

func core_vkBindBufferMemory(_ device: VkDevice?, _ buffer: VkBuffer?, _ memory: VkDeviceMemory?, _ memoryOffset: VkDeviceSize) -> VkResult {
  unsafe bindBuffer(buffer, memory, memoryOffset)
}

func core_vkBindBufferMemory2(_ device: VkDevice?, _ bindInfoCount: UInt32, _ pBindInfos: UnsafePointer<VkBindBufferMemoryInfo>?) -> VkResult {
  for i in 0..<Int(bindInfoCount) {
    let b = unsafe pBindInfos![i]
    let r = unsafe bindBuffer(b.buffer, b.memory, b.memoryOffset)
    if r != VK_SUCCESS { return r }
  }
  return VK_SUCCESS
}

func core_vkGetBufferDeviceAddress(_ device: VkDevice?, _ pInfo: UnsafePointer<VkBufferDeviceAddressInfo>?) -> VkDeviceAddress {
  guard let i = unsafe pInfo, let b = unsafe Handle.get(i.pointee.buffer, BufferObject.self) else { return 0 }
  return b.address ?? 0
}

// MARK: Buffer views

/// A buffer's range read as texels (VkBufferView): a core `BufferView`, and the texel-buffer slot it took when it was made
/// (the uniform one if the buffer can be a uniform texel buffer, the storage one if it can be a storage texel buffer).
final class BufferViewObject: CoreObject {
  let buffer: BufferObject
  let view: BufferView
  var texelSlot: UInt32?
  var storageTexelSlot: UInt32?
  init(buffer: BufferObject, view: BufferView) {
    self.buffer = buffer
    self.view = view
  }
}

func core_vkCreateBufferView(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkBufferViewCreateInfo>?,
                             _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                             _ pView: UnsafeMutablePointer<VkBufferView?>?) -> VkResult
{
  guard let d = unsafe Handle.get(device, DeviceObject.self), let info = unsafe pCreateInfo, let pView = unsafe pView,
    let buffer = unsafe Handle.get(info.pointee.buffer, BufferObject.self), let place = buffer.place
  else { return VK_ERROR_INITIALIZATION_FAILED }
  let c = unsafe info.pointee
  guard let format = unsafe pixelFormat(c.format) else {
    say(unsafe "unsupported: a texel buffer of format \(c.format.rawValue)")
    return VK_ERROR_FORMAT_NOT_SUPPORTED
  }
  let offset = unsafe UInt64(c.offset)
  let range = unsafe c.range == ~0 ? buffer.size - min(offset, buffer.size) : UInt64(c.range)
  let core = BufferView(place.memory, format: format, offset: place.offset + Int(offset), range: Int(range))
  let view = BufferViewObject(buffer: buffer, view: core)
  if buffer.usage & VK_BUFFER_USAGE_UNIFORM_TEXEL_BUFFER_BIT.rawValue != 0 && !d.features.uniformTexelBuffers
    || buffer.usage & VK_BUFFER_USAGE_STORAGE_TEXEL_BUFFER_BIT.rawValue != 0 && !d.features.storageTexelBuffers
  {
    say("unsupported: texel buffers")
    return VK_ERROR_FEATURE_NOT_PRESENT
  }
  do throws(GPUError) {
    if buffer.usage & VK_BUFFER_USAGE_UNIFORM_TEXEL_BUFFER_BIT.rawValue != 0 {
      guard let slot = d.takeSlot(.texel) else { return VK_ERROR_OUT_OF_DEVICE_MEMORY }
      view.texelSlot = slot
      try d.gpu.writeTexelBuffer(slot, core)
    }
    if buffer.usage & VK_BUFFER_USAGE_STORAGE_TEXEL_BUFFER_BIT.rawValue != 0 {
      guard let slot = d.takeSlot(.storageTexel) else {
        releaseBufferViewSlots(d, view)
        return VK_ERROR_OUT_OF_DEVICE_MEMORY
      }
      view.storageTexelSlot = slot
      try d.gpu.writeStorageTexelBuffer(slot, core)
    }
  } catch {
    releaseBufferViewSlots(d, view)
    return vkResult(error)
  }
  unsafe pView.pointee = Handle.make(view)
  return VK_SUCCESS
}

func releaseBufferViewSlots(_ d: DeviceObject, _ v: BufferViewObject) {
  if let s = v.texelSlot { d.giveSlot(.texel, s) }
  if let s = v.storageTexelSlot { d.giveSlot(.storageTexel, s) }
  v.texelSlot = nil
  v.storageTexelSlot = nil
}

func core_vkDestroyBufferView(_ device: VkDevice?, _ bufferView: VkBufferView?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let d = unsafe Handle.get(device, DeviceObject.self), let v = unsafe Handle.get(bufferView, BufferViewObject.self) else { return }
  releaseBufferViewSlots(d, v)
  unsafe Handle.destroy(bufferView)
}

// MARK: Images

/// The core's image that one or more of the layer's (an aliasing image shares its alias's).
final class SharedImage {
  let image: GPUImage
  var users = 1
  init(_ image: GPUImage) { self.image = image }
}

final class ImageObject: CoreObject {
  var shared: SharedImage
  var image: GPUImage { shared.image }
  let device: DeviceObject
  /// Made with VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT: its views may be of another compatible format.
  let mutableFormat: Bool
  /// Where the image is bound: the memory object (its handle's address) and the offset, nil while unbound.
  var bound: (memory: UInt, offset: UInt64)?
  init(image: GPUImage, device: DeviceObject, mutableFormat: Bool = false) {
    self.shared = SharedImage(image)
    self.device = device
    self.mutableFormat = mutableFormat
  }
}

/// Binds `image` to `memory` at `offset`. The core's images have memory of their own (the requirements are nominal), so what
/// aliases is what is bound to the same place and made alike: such an image reads the texels of the one before it, so it takes that
/// image's. Where the images differ, or overlap by a different offset, they stay apart.
func bindImage(_ image: ImageObject, memory: VkDeviceMemory?, offset: UInt64) -> VkResult {
  // A placed image is put in the memory: what aliases is what the core places at one offset.
  if image.image.descriptor.placed {
    guard let m = unsafe Handle.get(memory, MemoryObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
    do throws(GPUError) { try image.device.gpu.place(image.image, in: m.gpu, offset: Int(offset)) } catch { return vkResult(error) }
    image.device.state.run { image.bound = (unsafe UInt(bitPattern: memory), offset) }
    return VK_SUCCESS
  }
  let place = (memory: unsafe UInt(bitPattern: memory), offset: offset)
  let d = image.device
  var alias: ImageObject?
  d.state.run {
    image.bound = place
    for other in d.boundImages where other !== image && other.bound?.memory == place.memory && other.bound?.offset == place.offset
      && other.image.descriptor == image.image.descriptor && other.shared !== image.shared
    {
      alias = other
      break
    }
    if !d.boundImages.contains(where: { $0 === image }) { d.boundImages.append(image) }
  }
  guard let alias, image.shared.users == 1 else { return VK_SUCCESS }
  d.gpu.destroy(image.image)
  alias.shared.users += 1
  image.shared = alias.shared
  return VK_SUCCESS
}

/// The core's usage for a Vulkan image's, or nil where it names one the core hasn't.
func imageUsage(_ u: UInt32, format: PixelFormat, dimension: ImageDimension = .d2, _ gpu: any GPUDevice) -> ImageUsage? {
  var usage = ImageUsage(rawValue: 0)
  var rest = u
  func take(_ bit: VkImageUsageFlagBits, _ core: ImageUsage) {
    if rest & bit.rawValue != 0 {
      usage = usage | core
      rest &= ~bit.rawValue
    }
  }
  take(VK_IMAGE_USAGE_SAMPLED_BIT, .sampled)
  // An input attachment is read as a texture: the lowering fetches it from the heap at the fragment's own position.
  take(VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT, .sampled)
  take(VK_IMAGE_USAGE_STORAGE_BIT, .storage)
  take(VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT, .renderTarget)
  take(VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT, .depthStencilTarget)
  take(VK_IMAGE_USAGE_TRANSFER_SRC_BIT, .copySource)
  take(VK_IMAGE_USAGE_TRANSFER_DST_BIT, .copyDestination)
  // A transient attachment is a hint the device has no use for.
  rest &= ~VK_IMAGE_USAGE_TRANSIENT_ATTACHMENT_BIT.rawValue
  if rest != 0 { return nil }
  // Without the core's clears, vkCmdClearColorImage is a pass that clears: a destination is a target where one can be.
  if usage.contains(.copyDestination) && dimension != .d1 && !gpu.limits.features.clearImage && !format.isDepthStencil && !format.isCompressed
    && gpu.limits.formats(format).renderTarget
  {
    usage = usage | .renderTarget
  }
  return usage
}

func core_vkCreateImage(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkImageCreateInfo>?,
                        _ pAllocator: UnsafePointer<VkAllocationCallbacks>?, _ pImage: UnsafeMutablePointer<VkImage?>?) -> VkResult
{
  guard let d = unsafe Handle.get(device, DeviceObject.self), let info = unsafe pCreateInfo, let pImage = unsafe pImage else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let c = unsafe info.pointee
  let binding = VK_IMAGE_CREATE_SPARSE_BINDING_BIT.rawValue
  let residency = VK_IMAGE_CREATE_SPARSE_RESIDENCY_BIT.rawValue
  let aliased = VK_IMAGE_CREATE_SPARSE_ALIASED_BIT.rawValue
  // (A 3D image made 2D-array-compatible has 2D and 2D array views of its slices, which a pass draws into.)
  let sliced = unsafe c.imageType == VK_IMAGE_TYPE_3D ? VK_IMAGE_CREATE_2D_ARRAY_COMPATIBLE_BIT.rawValue : 0
  let known = VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT.rawValue | VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT.rawValue | VK_IMAGE_CREATE_ALIAS_BIT.rawValue | binding | residency | aliased | sliced
  guard unsafe c.flags & ~known == 0 else {
    say("unsupported: images made as array-compatible, block-texel-view-compatible, protected or disjoint")
    return VK_ERROR_FEATURE_NOT_PRESENT
  }
  let sparse = unsafe sparseFlags(c.flags, binding: binding, residency: residency, aliased: aliased) ?? SparseFlags()
  // A linear image is the core's placed image: its texels are put in memory the application maps (bindImage).
  guard unsafe c.tiling == VK_IMAGE_TILING_OPTIMAL || c.tiling == VK_IMAGE_TILING_LINEAR else {
    say("unsupported: an image of a tiling past optimal and linear")
    return VK_ERROR_FEATURE_NOT_PRESENT
  }
  let placed = unsafe c.tiling == VK_IMAGE_TILING_LINEAR
  guard let format = unsafe pixelFormat(c.format) else {
    say(unsafe "unsupported: an image of format \(c.format.rawValue)")
    return VK_ERROR_FORMAT_NOT_SUPPORTED
  }
  guard let usage = unsafe imageUsage(c.usage, format: format, dimension: c.imageType == VK_IMAGE_TYPE_1D ? .d1 : .d2, d.gpu) else {
    say("unsupported: an image usage past sampled, storage, input and colour or depth attachments and transfer")
    return VK_ERROR_FEATURE_NOT_PRESENT
  }
  let dimension: ImageDimension
  var depth: Int32 = 1
  if unsafe c.imageType == VK_IMAGE_TYPE_2D {
    dimension = unsafe c.flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT.rawValue != 0 ? .cube : .d2
  } else if unsafe c.imageType == VK_IMAGE_TYPE_3D {
    dimension = .d3
    depth = unsafe Int32(c.extent.depth)
  } else if unsafe c.imageType == VK_IMAGE_TYPE_1D {
    dimension = .d1
  } else {
    return VK_ERROR_FEATURE_NOT_PRESENT
  }
  let descriptor = unsafe ImageDescriptor(
    format: format, width: Int32(c.extent.width), height: Int32(c.extent.height), depth: depth, mipLevels: c.mipLevels,
    layers: c.arrayLayers, samples: c.samples.rawValue, dimension: dimension, usage: usage, sparse: sparse, placed: placed)
  do throws(GPUError) {
    let image = try d.gpu.makeImage(descriptor)
    let mutable = unsafe c.flags & VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT.rawValue != 0
    unsafe pImage.pointee = Handle.make(ImageObject(image: image, device: d, mutableFormat: mutable))
  } catch { return vkResult(error) }
  return VK_SUCCESS
}

func core_vkDestroyImage(_ device: VkDevice?, _ image: VkImage?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let i = unsafe Handle.get(image, ImageObject.self) else { return }
  i.device.state.run { i.device.boundImages.removeAll { $0 === i } }
  // The core's image goes with the last of the layer's images that holds it.
  i.shared.users -= 1
  if i.shared.users == 0 { i.device.gpu.destroy(i.image) }
  unsafe Handle.destroy(image)
}

/// An image's memory is the device's: the requirements are nominal (every texel of every mip level and layer, in any
/// type), and binding keeps nothing.
func imageRequirements(_ i: ImageObject) -> VkMemoryRequirements {
  // A placed image: the core says how much memory, and how it is aligned; any of the types may hold it (the device says at `place`).
  if i.image.descriptor.placed, let need = try? i.device.gpu.placedRequirements(i.image) {
    let a = UInt64(max(need.alignment, 1))
    return VkMemoryRequirements(size: (UInt64(need.size) + a - 1) / a * a, alignment: a, memoryTypeBits: MemoryTypes.allBits)
  }
  // A sparse image: its opaque range in the core's pages, bound from the device's own memory.
  if !i.image.descriptor.sparse.isEmpty, let need = try? i.device.gpu.sparseRequirements(i.image) {
    let page = UInt64(max(need.pageBytes, 1))
    return VkMemoryRequirements(size: (UInt64(need.size) + page - 1) / page * page, alignment: page,
                                memoryTypeBits: 1 << MemoryTypes.device)
  }
  var bytes: UInt64 = 0
  let d = i.image.descriptor
  for level in 0..<d.mipLevels { bytes += UInt64(d.byteSize(mip: level)) }
  bytes *= UInt64(d.layers) * UInt64(max(d.samples, 1))
  return VkMemoryRequirements(size: (bytes + 255) & ~255, alignment: 256, memoryTypeBits: MemoryTypes.allBits)
}

func core_vkGetImageMemoryRequirements(_ device: VkDevice?, _ image: VkImage?,
                                       _ pMemoryRequirements: UnsafeMutablePointer<VkMemoryRequirements>?)
{
  guard let i = unsafe Handle.get(image, ImageObject.self) else { return }
  unsafe pMemoryRequirements?.pointee = imageRequirements(i)
}

func core_vkGetImageMemoryRequirements2(_ device: VkDevice?, _ pInfo: UnsafePointer<VkImageMemoryRequirementsInfo2>?,
                                        _ pMemoryRequirements: UnsafeMutablePointer<VkMemoryRequirements2>?)
{
  guard let n = unsafe pInfo, let i = unsafe Handle.get(n.pointee.image, ImageObject.self) else { return }
  unsafe pMemoryRequirements?.pointee.memoryRequirements = imageRequirements(i)
  unsafe fillDedicatedRequirements(pMemoryRequirements?.pointee.pNext)
}

// MARK: Sparse images' requirements

/// Vulkan's sparse image format properties for the core's.
func sparseFormatProperties(_ p: SparseImageFormatProperties) -> VkSparseImageFormatProperties {
  var flags: UInt32 = 0
  if p.singleMipTail { flags |= VK_SPARSE_IMAGE_FORMAT_SINGLE_MIPTAIL_BIT.rawValue }
  if p.alignedMipSize { flags |= VK_SPARSE_IMAGE_FORMAT_ALIGNED_MIP_SIZE_BIT.rawValue }
  if p.nonStandardBlockSize { flags |= VK_SPARSE_IMAGE_FORMAT_NONSTANDARD_BLOCK_SIZE_BIT.rawValue }
  return VkSparseImageFormatProperties(aspectMask: vkAspectMask(p.aspects),
                                       imageGranularity: VkExtent3D(width: p.blockShape.width, height: p.blockShape.height,
                                                                    depth: p.blockShape.depth),
                                       flags: flags)
}

/// Vulkan's aspect bits for the core's aspects.
func vkAspectMask(_ a: ImageAspects) -> UInt32 {
  var m: UInt32 = 0
  if a.contains(.color) { m |= VK_IMAGE_ASPECT_COLOR_BIT.rawValue }
  if a.contains(.depth) { m |= VK_IMAGE_ASPECT_DEPTH_BIT.rawValue }
  if a.contains(.stencil) { m |= VK_IMAGE_ASPECT_STENCIL_BIT.rawValue }
  return m
}

/// A sparse image's requirements, an aspect each: none for an image not made used partly bound.
func sparseImageRequirements(_ i: ImageObject) -> [VkSparseImageMemoryRequirements] {
  guard i.image.descriptor.sparse.contains(.residency), let all = try? i.device.gpu.sparseImageRequirements(i.image) else { return [] }
  return all.map { r in
    VkSparseImageMemoryRequirements(formatProperties: sparseFormatProperties(r.format), imageMipTailFirstLod: r.mipTailFirstLevel,
                                    imageMipTailSize: VkDeviceSize(r.mipTailSize), imageMipTailOffset: VkDeviceSize(r.mipTailOffset),
                                    imageMipTailStride: VkDeviceSize(r.mipTailStride))
  }
}

func core_vkGetImageSparseMemoryRequirements(_ device: VkDevice?, _ image: VkImage?,
                                             _ pSparseMemoryRequirementCount: UnsafeMutablePointer<UInt32>?,
                                             _ pSparseMemoryRequirements: UnsafeMutablePointer<VkSparseImageMemoryRequirements>?)
{
  guard let i = unsafe Handle.get(image, ImageObject.self), let pCount = unsafe pSparseMemoryRequirementCount else { return }
  let all = sparseImageRequirements(i)
  guard let out = unsafe pSparseMemoryRequirements else {
    unsafe pCount.pointee = UInt32(all.count)
    return
  }
  let n = min(Int(unsafe pCount.pointee), all.count)
  for k in 0..<n { unsafe out[k] = all[k] }
  unsafe pCount.pointee = UInt32(n)
}

func core_vkGetImageSparseMemoryRequirements2(_ device: VkDevice?, _ pInfo: UnsafePointer<VkImageSparseMemoryRequirementsInfo2>?,
                                              _ pSparseMemoryRequirementCount: UnsafeMutablePointer<UInt32>?,
                                              _ pSparseMemoryRequirements: UnsafeMutablePointer<VkSparseImageMemoryRequirements2>?)
{
  guard let info = unsafe pInfo, let i = unsafe Handle.get(info.pointee.image, ImageObject.self),
    let pCount = unsafe pSparseMemoryRequirementCount
  else { return }
  let all = sparseImageRequirements(i)
  guard let out = unsafe pSparseMemoryRequirements else {
    unsafe pCount.pointee = UInt32(all.count)
    return
  }
  let n = min(Int(unsafe pCount.pointee), all.count)
  for k in 0..<n { unsafe out[k].memoryRequirements = all[k] }
  unsafe pCount.pointee = UInt32(n)
}

func core_vkBindImageMemory(_ device: VkDevice?, _ image: VkImage?, _ memory: VkDeviceMemory?, _ memoryOffset: VkDeviceSize) -> VkResult {
  guard let i = unsafe Handle.get(image, ImageObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  return unsafe bindImage(i, memory: memory, offset: UInt64(memoryOffset))
}

func core_vkBindImageMemory2(_ device: VkDevice?, _ bindInfoCount: UInt32, _ pBindInfos: UnsafePointer<VkBindImageMemoryInfo>?) -> VkResult {
  for k in 0..<Int(bindInfoCount) {
    guard let i = unsafe Handle.get(pBindInfos![k].image, ImageObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
    if let memory = unsafe pBindInfos![k].memory {
      let r = unsafe bindImage(i, memory: memory, offset: UInt64(unsafe pBindInfos![k].memoryOffset))
      if r != VK_SUCCESS { return r }
    }
  }
  return VK_SUCCESS
}

// MARK: Image views

final class ImageViewObject: CoreObject {
  let image: ImageObject
  /// The view as the core says it: the part of the image, the format, the dimension and the aspects.
  let view: ImageView
  /// The heap slots the view holds. A view takes one when it is first written to a descriptor, not when it is made: a device
  /// has far fewer slots than an application may make views.
  var textureSlot: UInt32?
  var storageSlot: UInt32?
  /// Whether the view may be held in the texture array and the storage array (judged when it was made).
  var textured = false
  var stored = false
  init(image: ImageObject, view: ImageView) {
    self.image = image
    self.view = view
  }

  /// The texture slot, taken and written on first use; nil for a view not made to be sampled or where the heap is full.
  func heapTexture() -> UInt32? {
    if let textureSlot { return textureSlot }
    guard textured else { return nil }
    let d = image.device
    guard let slot = d.takeSlot(.texture) else { return nil }
    do throws(GPUError) { try d.gpu.writeTexture(slot, view) } catch {
      d.giveSlot(.texture, slot)
      return nil
    }
    textureSlot = slot
    return slot
  }

  /// The storage slot, as `heapTexture` takes the texture's.
  func heapStorage() -> UInt32? {
    if let storageSlot { return storageSlot }
    guard stored else { return nil }
    let d = image.device
    guard let slot = d.takeSlot(.storageImage) else { return nil }
    // A storage image reads and writes the texels as they are: Vulkan allows a mapping only where the view is sampled.
    var storage = view
    storage.swizzle = .identity
    do throws(GPUError) { try d.gpu.writeStorageImage(slot, storage) } catch {
      d.giveSlot(.storageImage, slot)
      return nil
    }
    storageSlot = slot
    return slot
  }
}

func viewDimension(_ t: VkImageViewType) -> ImageViewDimension? {
  if t == VK_IMAGE_VIEW_TYPE_2D { return .d2 }
  if t == VK_IMAGE_VIEW_TYPE_2D_ARRAY { return .d2Array }
  if t == VK_IMAGE_VIEW_TYPE_CUBE { return .cube }
  if t == VK_IMAGE_VIEW_TYPE_CUBE_ARRAY { return .cubeArray }
  if t == VK_IMAGE_VIEW_TYPE_3D { return .d3 }
  if t == VK_IMAGE_VIEW_TYPE_1D { return .d1 }
  if t == VK_IMAGE_VIEW_TYPE_1D_ARRAY { return .d1Array }
  return nil
}

/// The core's component mapping for a Vulkan one.
func componentSwizzle(_ s: VkComponentSwizzle) -> ComponentSwizzle {
  if s == VK_COMPONENT_SWIZZLE_ZERO { return .zero }
  if s == VK_COMPONENT_SWIZZLE_ONE { return .one }
  if s == VK_COMPONENT_SWIZZLE_R { return .r }
  if s == VK_COMPONENT_SWIZZLE_G { return .g }
  if s == VK_COMPONENT_SWIZZLE_B { return .b }
  if s == VK_COMPONENT_SWIZZLE_A { return .a }
  return .identity
}

func componentMapping(_ m: VkComponentMapping) -> ComponentMapping {
  ComponentMapping(r: componentSwizzle(m.r), g: componentSwizzle(m.g), b: componentSwizzle(m.b), a: componentSwizzle(m.a))
}

func core_vkCreateImageView(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkImageViewCreateInfo>?,
                            _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                            _ pView: UnsafeMutablePointer<VkImageView?>?) -> VkResult
{
  guard let d = unsafe Handle.get(device, DeviceObject.self), let info = unsafe pCreateInfo, let pView = unsafe pView,
    let image = unsafe Handle.get(info.pointee.image, ImageObject.self)
  else { return VK_ERROR_INITIALIZATION_FAILED }
  let c = unsafe info.pointee
  let r = unsafe c.subresourceRange
  guard let dimension = viewDimension(unsafe c.viewType) else {
    say("unsupported: a view type of \(unsafe c.viewType.rawValue)")
    return VK_ERROR_FEATURE_NOT_PRESENT
  }
  guard let format = unsafe pixelFormat(c.format) else {
    say(unsafe "unsupported: a view of format \(c.format.rawValue)")
    return VK_ERROR_FORMAT_NOT_SUPPORTED
  }
  let swizzle = unsafe componentMapping(c.components)
  let aspects = imageAspects(r.aspectMask)
  if aspects.isEmpty { return VK_ERROR_INITIALIZATION_FAILED }
  let remaining = ~UInt32(0)
  let core = ImageView(
    image.image, format: format, dimension: dimension, baseMip: r.baseMipLevel,
    mipCount: r.levelCount == remaining ? nil : r.levelCount, baseLayer: r.baseArrayLayer,
    layerCount: r.layerCount == remaining ? nil : r.layerCount, aspects: aspects, swizzle: swizzle)
  let view = ImageViewObject(image: image, view: core)
  // What the core refuses of a view (a part of an image, a format, a dimension) it refuses when the view meets the heap,
  // a pass or a copy; a view the heap is to hold is judged now.
  let single = aspects == .color || aspects == .depth || aspects == .stencil
  // (The heap slots themselves are taken when the view is written to a descriptor.)
  if image.image.usage.contains(.sampled) && single {
    if let e = core.check(for: .texture, limits: d.gpu.limits) { return vkResult(e) }
    view.textured = true
  }
  if image.image.usage.contains(.storage) && core.mipCount == 1 && !format.isDepthStencil {
    var storage = core
    storage.swizzle = .identity
    if let e = storage.check(for: .storage, limits: d.gpu.limits) { return vkResult(e) }
    view.stored = true
  }
  unsafe pView.pointee = Handle.make(view)
  return VK_SUCCESS
}

func releaseViewSlots(_ d: DeviceObject, _ v: ImageViewObject) {
  if let s = v.textureSlot { d.giveSlot(.texture, s) }
  if let s = v.storageSlot { d.giveSlot(.storageImage, s) }
  v.textureSlot = nil
  v.storageSlot = nil
}

func core_vkDestroyImageView(_ device: VkDevice?, _ imageView: VkImageView?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let d = unsafe Handle.get(device, DeviceObject.self), let v = unsafe Handle.get(imageView, ImageViewObject.self) else { return }
  releaseViewSlots(d, v)
  unsafe Handle.destroy(imageView)
}

// MARK: Samplers

final class SamplerObject: CoreObject {
  let slot: UInt32
  init(slot: UInt32) { self.slot = slot }
}

func samplerAddressMode(_ m: VkSamplerAddressMode) -> SamplerAddressMode? {
  if m == VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE { return .clampToEdge }
  if m == VK_SAMPLER_ADDRESS_MODE_REPEAT { return .repeat }
  if m == VK_SAMPLER_ADDRESS_MODE_MIRRORED_REPEAT { return .mirroredRepeat }
  if m == VK_SAMPLER_ADDRESS_MODE_MIRROR_CLAMP_TO_EDGE { return .mirrorClampToEdge }
  if m == VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_BORDER { return .clampToBorder }
  return nil
}

/// Whether the border colour is one the sampler gives itself (VK_EXT_custom_border_color's, float or integer).
func isCustomBorder(_ c: VkBorderColor) -> Bool { c.rawValue == 1000287003 || c.rawValue == 1000287004 }

func borderColor(_ c: VkBorderColor) -> BorderColor? {
  if c == VK_BORDER_COLOR_FLOAT_TRANSPARENT_BLACK { return .transparentBlackFloat }
  if c == VK_BORDER_COLOR_INT_TRANSPARENT_BLACK { return .transparentBlackInt }
  if c == VK_BORDER_COLOR_FLOAT_OPAQUE_BLACK { return .opaqueBlackFloat }
  if c == VK_BORDER_COLOR_INT_OPAQUE_BLACK { return .opaqueBlackInt }
  if c == VK_BORDER_COLOR_FLOAT_OPAQUE_WHITE { return .opaqueWhiteFloat }
  if c == VK_BORDER_COLOR_INT_OPAQUE_WHITE { return .opaqueWhiteInt }
  return nil
}

func compareOp(_ o: VkCompareOp) -> CompareOp {
  if o == VK_COMPARE_OP_NEVER { return .never }
  if o == VK_COMPARE_OP_LESS { return .less }
  if o == VK_COMPARE_OP_EQUAL { return .equal }
  if o == VK_COMPARE_OP_LESS_OR_EQUAL { return .lessOrEqual }
  if o == VK_COMPARE_OP_GREATER { return .greater }
  if o == VK_COMPARE_OP_NOT_EQUAL { return .notEqual }
  if o == VK_COMPARE_OP_GREATER_OR_EQUAL { return .greaterOrEqual }
  return .always
}

func core_vkCreateSampler(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkSamplerCreateInfo>?,
                          _ pAllocator: UnsafePointer<VkAllocationCallbacks>?, _ pSampler: UnsafeMutablePointer<VkSampler?>?) -> VkResult
{
  guard let d = unsafe Handle.get(device, DeviceObject.self), let info = unsafe pCreateInfo, let pSampler = unsafe pSampler else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let c = unsafe info.pointee
  guard let u = samplerAddressMode(unsafe c.addressModeU), let v = samplerAddressMode(unsafe c.addressModeV),
    let w = samplerAddressMode(unsafe c.addressModeW), let border = (isCustomBorder(unsafe c.borderColor) ? BorderColor.transparentBlackFloat : borderColor(unsafe c.borderColor))
  else {
    say("unsupported: a sampler address mode or a custom border colour")
    return VK_ERROR_FEATURE_NOT_PRESENT
  }
  // A colour of its own is in the extension's structure on the sampler's chain.
  var custom: CustomBorderColor?
  if unsafe isCustomBorder(c.borderColor) {
    guard let q = unsafe findStructure(c.pNext, VK_STRUCTURE_TYPE_SAMPLER_CUSTOM_BORDER_COLOR_CREATE_INFO_EXT) else {
      say("invalid: a custom border colour with no VkSamplerCustomBorderColorCreateInfoEXT")
      return VK_ERROR_INITIALIZATION_FAILED
    }
    let v = unsafe q.assumingMemoryBound(to: VkSamplerCustomBorderColorCreateInfoEXT.self).pointee.customBorderColor
    if unsafe c.borderColor.rawValue == 1000287003 {
      custom = unsafe .float(v.float32.0, v.float32.1, v.float32.2, v.float32.3)
    } else {
      custom = unsafe .int(v.int32.0, v.int32.1, v.int32.2, v.int32.3)
    }
  }
  // A colour of its own is read only where an axis clamps to the border.
  let addressedAtBorder = u == .clampToBorder || v == .clampToBorder || w == .clampToBorder
  let descriptor = unsafe SamplerDescriptor(
    minFilter: c.minFilter == VK_FILTER_NEAREST ? .nearest : .linear, magFilter: c.magFilter == VK_FILTER_NEAREST ? .nearest : .linear,
    mipmapMode: c.mipmapMode == VK_SAMPLER_MIPMAP_MODE_NEAREST ? .nearest : .linear, addressModeU: u, addressModeV: v,
    addressModeW: w, borderColor: border, mipLodBias: c.mipLodBias, minLod: c.minLod, maxLod: c.maxLod,
    maxAnisotropy: c.anisotropyEnable != 0 ? c.maxAnisotropy : 1, compare: c.compareEnable != 0 ? compareOp(c.compareOp) : nil,
    unnormalizedCoordinates: c.unnormalizedCoordinates != 0, customBorderColor: addressedAtBorder ? custom : nil)
  guard let slot = d.takeSlot(.sampler) else { return VK_ERROR_OUT_OF_DEVICE_MEMORY }
  do throws(GPUError) {
    try d.gpu.writeSampler(slot, descriptor)
  } catch {
    d.giveSlot(.sampler, slot)
    return vkResult(error)
  }
  unsafe pSampler.pointee = Handle.make(SamplerObject(slot: slot))
  return VK_SUCCESS
}

func core_vkDestroySampler(_ device: VkDevice?, _ sampler: VkSampler?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let d = unsafe Handle.get(device, DeviceObject.self), let s = unsafe Handle.get(sampler, SamplerObject.self) else { return }
  d.giveSlot(.sampler, s.slot)
  unsafe Handle.destroy(sampler)
}
