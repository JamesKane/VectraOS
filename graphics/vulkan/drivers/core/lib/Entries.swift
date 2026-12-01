// SPDX-License-Identifier: BSD-3-Clause

// The core commands of Vulkan 1.1 to 1.3 that sit beside the layer's main files (the version the layer advertises
// must resolve every one of them): device groups (one group of one device), external handle types (none), tools (none),
// descriptor set layout support, private data, descriptor update templates, the 1.3 memory requirement queries, and the
// commands of state the layer's pipelines don't take as dynamic (they record a failure, as a command the core can't do
// does). Each says what it does for the one device the layer has.

import GPUCore
import TDVulkan

// MARK: Device groups

func core_vkEnumeratePhysicalDeviceGroups(_ instance: VkInstance?, _ pPhysicalDeviceGroupCount: UnsafeMutablePointer<UInt32>?,
                                          _ pPhysicalDeviceGroupProperties: UnsafeMutablePointer<VkPhysicalDeviceGroupProperties>?) -> VkResult
{
  guard let i = unsafe Handle.get(instance, InstanceObject.self), let pCount = unsafe pPhysicalDeviceGroupCount else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  guard let out = unsafe pPhysicalDeviceGroupProperties else {
    unsafe pCount.pointee = 1
    return VK_SUCCESS
  }
  if unsafe pCount.pointee == 0 { return VK_INCOMPLETE }
  unsafe withUnsafeMutableBytes(of: &out[0].physicalDevices) { raw in
    unsafe raw.initializeMemory(as: UInt8.self, repeating: 0)
    unsafe raw.storeBytes(of: UInt(bitPattern: i.physicalHandle), toByteOffset: 0, as: UInt.self)
  }
  unsafe out[0].physicalDeviceCount = 1
  unsafe out[0].subsetAllocation = 0
  unsafe pCount.pointee = 1
  return VK_SUCCESS
}

/// One device in the group: no device is another's peer, so no feature is given.
func core_vkGetDeviceGroupPeerMemoryFeatures(_ device: VkDevice?, _ heapIndex: UInt32, _ localDeviceIndex: UInt32, _ remoteDeviceIndex: UInt32,
                                             _ pPeerMemoryFeatures: UnsafeMutablePointer<VkPeerMemoryFeatureFlags>?)
{
  unsafe pPeerMemoryFeatures?.pointee = 0
}

/// The mask names the one device; another mask is one the core can't do.
func core_vkCmdSetDeviceMask(_ commandBuffer: VkCommandBuffer?, _ deviceMask: UInt32) {
  guard let b = unsafe Handle.get(commandBuffer, CommandBufferObject.self) else { return }
  if deviceMask != 1 { b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "a device mask \(deviceMask) in a group of one device") }
}

/// A dispatch from workgroup (0, 0, 0): the layer's lowering numbers workgroups from zero, so a base is one it can't do.
func core_vkCmdDispatchBase(_ commandBuffer: VkCommandBuffer?, _ baseGroupX: UInt32, _ baseGroupY: UInt32, _ baseGroupZ: UInt32,
                            _ groupCountX: UInt32, _ groupCountY: UInt32, _ groupCountZ: UInt32)
{
  guard let b = unsafe Handle.get(commandBuffer, CommandBufferObject.self) else { return }
  if baseGroupX != 0 || baseGroupY != 0 || baseGroupZ != 0 {
    b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "a dispatch from a base workgroup")
    return
  }
  unsafe core_vkCmdDispatch(commandBuffer, groupCountX, groupCountY, groupCountZ)
}

// MARK: External handle types, tools

/// The layer shares no handle type of a buffer, a fence or a semaphore: every set of types comes back empty.
func core_vkGetPhysicalDeviceExternalBufferProperties(_ physicalDevice: VkPhysicalDevice?,
                                                      _ pExternalBufferInfo: UnsafePointer<VkPhysicalDeviceExternalBufferInfo>?,
                                                      _ pExternalBufferProperties: UnsafeMutablePointer<VkExternalBufferProperties>?)
{
  unsafe pExternalBufferProperties?.pointee.externalMemoryProperties = VkExternalMemoryProperties()
}

func core_vkGetPhysicalDeviceExternalFenceProperties(_ physicalDevice: VkPhysicalDevice?,
                                                     _ pExternalFenceInfo: UnsafePointer<VkPhysicalDeviceExternalFenceInfo>?,
                                                     _ pExternalFenceProperties: UnsafeMutablePointer<VkExternalFenceProperties>?)
{
  guard let p = unsafe pExternalFenceProperties else { return }
  unsafe p.pointee.exportFromImportedHandleTypes = 0
  unsafe p.pointee.compatibleHandleTypes = 0
  unsafe p.pointee.externalFenceFeatures = 0
}

func core_vkGetPhysicalDeviceExternalSemaphoreProperties(_ physicalDevice: VkPhysicalDevice?,
                                                         _ pExternalSemaphoreInfo: UnsafePointer<VkPhysicalDeviceExternalSemaphoreInfo>?,
                                                         _ pExternalSemaphoreProperties: UnsafeMutablePointer<VkExternalSemaphoreProperties>?)
{
  guard let p = unsafe pExternalSemaphoreProperties else { return }
  unsafe p.pointee.exportFromImportedHandleTypes = 0
  unsafe p.pointee.compatibleHandleTypes = 0
  unsafe p.pointee.externalSemaphoreFeatures = 0
}

/// No tool (a profiler, a validation layer, a tracer) sits in the layer's way.
func core_vkGetPhysicalDeviceToolProperties(_ physicalDevice: VkPhysicalDevice?, _ pToolCount: UnsafeMutablePointer<UInt32>?,
                                            _ pToolProperties: UnsafeMutablePointer<VkPhysicalDeviceToolProperties>?) -> VkResult
{
  unsafe pToolCount?.pointee = 0
  return VK_SUCCESS
}

// MARK: Descriptor set layout support

/// How many descriptors of all kinds a set may hold: the sum of what the limits give each kind, and never under the 1024 the
/// specification asks.
func maxPerSetDescriptors(_ l: DeviceLimits) -> UInt32 {
  let sum =
    UInt64(l.heapSamplers) + (1 << 12) + (1 << 12) + UInt64(l.heapTextures) + UInt64(l.heapStorageImages) + UInt64(l.heapTextures)
  return UInt32(min(max(sum, 1024), 1 << 24))
}

/// Whether a set layout of `info` can be made: what `vkCreateDescriptorSetLayout` takes. The kinds are the layer's, each count is
/// the set's limit for it, and an immutable sampler is of a sampler kind.
func core_vkGetDescriptorSetLayoutSupport(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkDescriptorSetLayoutCreateInfo>?,
                                          _ pSupport: UnsafeMutablePointer<VkDescriptorSetLayoutSupport>?)
{
  guard let d = unsafe Handle.get(device, DeviceObject.self), let info = unsafe pCreateInfo, let out = unsafe pSupport else { return }
  var ok = true
  var properties = VkPhysicalDeviceProperties()
  fillProperties(d.gpu, &properties)
  let limit = properties.limits
  var samplers: UInt64 = 0
  var sampled: UInt64 = 0
  var uniform: UInt64 = 0
  var storage: UInt64 = 0
  var storageImages: UInt64 = 0
  var inputs: UInt64 = 0
  var uniformDynamic: UInt64 = 0
  var storageDynamic: UInt64 = 0
  var total: UInt64 = 0
  var inlineBlocks: UInt32 = 0
  for i in 0..<Int(unsafe info.pointee.bindingCount) {
    let b = unsafe info.pointee.pBindings[i]
    guard let kind = unsafe descriptorKind(b.descriptorType) else {
      ok = false
      continue
    }
    if unsafe b.pImmutableSamplers != nil && !(kind == .sampler || kind == .combinedImageSampler) { ok = false }
    if unsafe b.descriptorType == VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK {
      // The count is bytes: a multiple of 4, up to the block limit; and a set has only so many blocks.
      inlineBlocks += 1
      if unsafe b.descriptorCount % 4 != 0 || b.descriptorCount > maxInlineUniformBlockSize || inlineBlocks > maxInlineUniformBlocks { ok = false }
      continue
    }
    let n = UInt64(unsafe b.descriptorCount)
    total += n
    let t = unsafe b.descriptorType
    if t == VK_DESCRIPTOR_TYPE_SAMPLER { samplers += n } else if t == VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER {
      samplers += n
      sampled += n
    } else if t == VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE || t == VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER { sampled += n } else if t
      == VK_DESCRIPTOR_TYPE_STORAGE_IMAGE || t == VK_DESCRIPTOR_TYPE_STORAGE_TEXEL_BUFFER
    {
      storageImages += n
    } else if t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER { uniform += n } else if t == VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC {
      uniform += n
      uniformDynamic += n
    } else if t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER { storage += n } else if t == VK_DESCRIPTOR_TYPE_STORAGE_BUFFER_DYNAMIC {
      storage += n
      storageDynamic += n
    } else if t == VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT { inputs += n }
  }
  if samplers > UInt64(limit.maxDescriptorSetSamplers) || samplers > UInt64(limit.maxPerStageDescriptorSamplers) { ok = false }
  if sampled > UInt64(limit.maxDescriptorSetSampledImages) || sampled > UInt64(limit.maxPerStageDescriptorSampledImages) { ok = false }
  if uniform > UInt64(limit.maxDescriptorSetUniformBuffers) || uniform > UInt64(limit.maxPerStageDescriptorUniformBuffers) { ok = false }
  if storage > UInt64(limit.maxDescriptorSetStorageBuffers) || storage > UInt64(limit.maxPerStageDescriptorStorageBuffers) { ok = false }
  if storageImages > UInt64(limit.maxDescriptorSetStorageImages) || storageImages > UInt64(limit.maxPerStageDescriptorStorageImages) {
    ok = false
  }
  if inputs > UInt64(limit.maxDescriptorSetInputAttachments) || inputs > UInt64(limit.maxPerStageDescriptorInputAttachments) { ok = false }
  if uniformDynamic > UInt64(limit.maxDescriptorSetUniformBuffersDynamic) || storageDynamic > UInt64(limit.maxDescriptorSetStorageBuffersDynamic)
  {
    ok = false
  }
  if total > UInt64(maxPerSetDescriptors(d.gpu.limits)) { ok = false }
  unsafe out.pointee.supported = ok ? 1 : 0
  // The layer has no variable-count bindings: the structure for them says none.
  var next = unsafe UnsafeMutableRawPointer(out.pointee.pNext)
  while let q = unsafe next {
    if unsafe chainType(q) == VK_STRUCTURE_TYPE_DESCRIPTOR_SET_VARIABLE_DESCRIPTOR_COUNT_LAYOUT_SUPPORT {
      unsafe q.assumingMemoryBound(to: VkDescriptorSetVariableDescriptorCountLayoutSupport.self).pointee.maxVariableDescriptorCount = 0
    }
    unsafe next = unsafe chainNext(q)
  }
}

// MARK: Private data

/// A slot (VK_PRIVATE_DATA_SLOT): a value for each (object type, handle) the application has set.
final class PrivateDataSlotObject: CoreObject {
  var types: [UInt32] = []
  var handles: [UInt64] = []
  var values: [UInt64] = []

  func index(_ type: UInt32, _ handle: UInt64) -> Int? {
    for i in types.indices where types[i] == type && handles[i] == handle { return i }
    return nil
  }
}

func core_vkCreatePrivateDataSlot(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkPrivateDataSlotCreateInfo>?,
                                  _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                                  _ pPrivateDataSlot: UnsafeMutablePointer<VkPrivateDataSlot?>?) -> VkResult
{
  guard let out = unsafe pPrivateDataSlot else { return VK_ERROR_INITIALIZATION_FAILED }
  unsafe out.pointee = Handle.make(PrivateDataSlotObject())
  return VK_SUCCESS
}

func core_vkDestroyPrivateDataSlot(_ device: VkDevice?, _ privateDataSlot: VkPrivateDataSlot?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  unsafe Handle.destroy(privateDataSlot)
}

func core_vkSetPrivateData(_ device: VkDevice?, _ objectType: VkObjectType, _ objectHandle: UInt64, _ privateDataSlot: VkPrivateDataSlot?,
                           _ data: UInt64) -> VkResult
{
  guard let s = unsafe Handle.get(privateDataSlot, PrivateDataSlotObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  if let i = s.index(objectType.rawValue, objectHandle) { s.values[i] = data } else {
    s.types.append(objectType.rawValue)
    s.handles.append(objectHandle)
    s.values.append(data)
  }
  return VK_SUCCESS
}

func core_vkGetPrivateData(_ device: VkDevice?, _ objectType: VkObjectType, _ objectHandle: UInt64, _ privateDataSlot: VkPrivateDataSlot?,
                           _ pData: UnsafeMutablePointer<UInt64>?)
{
  guard let out = unsafe pData else { return }
  if let s = unsafe Handle.get(privateDataSlot, PrivateDataSlotObject.self), let i = s.index(objectType.rawValue, objectHandle) {
    unsafe out.pointee = s.values[i]
  } else {
    unsafe out.pointee = 0
  }
}

// MARK: Descriptor update templates

@safe final class DescriptorUpdateTemplateObject: CoreObject {
  var entries: [VkDescriptorUpdateTemplateEntry] = []
}

func core_vkCreateDescriptorUpdateTemplate(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkDescriptorUpdateTemplateCreateInfo>?,
                                           _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                                           _ pDescriptorUpdateTemplate: UnsafeMutablePointer<VkDescriptorUpdateTemplate?>?) -> VkResult
{
  guard let info = unsafe pCreateInfo, let out = unsafe pDescriptorUpdateTemplate else { return VK_ERROR_INITIALIZATION_FAILED }
  // Push descriptors are not the layer's (no VK_KHR_push_descriptor).
  if unsafe info.pointee.templateType != VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_DESCRIPTOR_SET {
    say("unsupported: a descriptor update template of push descriptors")
    return VK_ERROR_FEATURE_NOT_PRESENT
  }
  let t = DescriptorUpdateTemplateObject()
  for i in 0..<Int(unsafe info.pointee.descriptorUpdateEntryCount) { unsafe t.entries.append(info.pointee.pDescriptorUpdateEntries[i]) }
  unsafe out.pointee = Handle.make(t)
  return VK_SUCCESS
}

func core_vkDestroyDescriptorUpdateTemplate(_ device: VkDevice?, _ descriptorUpdateTemplate: VkDescriptorUpdateTemplate?,
                                            _ pAllocator: UnsafePointer<VkAllocationCallbacks>?)
{
  unsafe Handle.destroy(descriptorUpdateTemplate)
}

/// The update the template describes, as writes: one for each descriptor, read from the data at the entry's offset and stride.
func core_vkUpdateDescriptorSetWithTemplate(_ device: VkDevice?, _ descriptorSet: VkDescriptorSet?,
                                            _ descriptorUpdateTemplate: VkDescriptorUpdateTemplate?, _ pData: UnsafeRawPointer?)
{
  guard let t = unsafe Handle.get(descriptorUpdateTemplate, DescriptorUpdateTemplateObject.self), let data = unsafe pData else { return }
  for e in t.entries {
    if e.descriptorType == VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK {
      // An inline block's entry: descriptorCount bytes at the entry's offset, written from dstArrayElement bytes into the block.
      var block = unsafe VkWriteDescriptorSetInlineUniformBlock()
      unsafe block.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_INLINE_UNIFORM_BLOCK
      unsafe block.dataSize = e.descriptorCount
      unsafe block.pData = unsafe data + Int(e.offset)
      unsafe withUnsafePointer(to: &block) { b in
        var w = unsafe VkWriteDescriptorSet()
        unsafe w.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET
        unsafe w.pNext = UnsafeRawPointer(b)
        unsafe w.dstSet = unsafe descriptorSet
        unsafe w.dstBinding = e.dstBinding
        unsafe w.dstArrayElement = e.dstArrayElement
        unsafe w.descriptorCount = e.descriptorCount
        unsafe w.descriptorType = e.descriptorType
        unsafe withUnsafePointer(to: &w) { unsafe core_vkUpdateDescriptorSets(device, 1, $0, 0, nil) }
      }
      continue
    }
    for k in 0..<Int(e.descriptorCount) {
      let at = unsafe data + Int(e.offset) + k * Int(e.stride)
      var w = unsafe VkWriteDescriptorSet()
      unsafe w.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET
      unsafe w.dstSet = unsafe descriptorSet
      unsafe w.dstBinding = e.dstBinding
      unsafe w.dstArrayElement = e.dstArrayElement + UInt32(k)
      unsafe w.descriptorCount = 1
      unsafe w.descriptorType = e.descriptorType
      if e.descriptorType == VK_DESCRIPTOR_TYPE_SAMPLER || e.descriptorType == VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER
        || e.descriptorType == VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE || e.descriptorType == VK_DESCRIPTOR_TYPE_STORAGE_IMAGE
        || e.descriptorType == VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT
      {
        unsafe w.pImageInfo = at.assumingMemoryBound(to: VkDescriptorImageInfo.self)
      } else if e.descriptorType == VK_DESCRIPTOR_TYPE_UNIFORM_TEXEL_BUFFER || e.descriptorType == VK_DESCRIPTOR_TYPE_STORAGE_TEXEL_BUFFER {
        unsafe w.pTexelBufferView = at.assumingMemoryBound(to: VkBufferView?.self)
      } else {
        unsafe w.pBufferInfo = at.assumingMemoryBound(to: VkDescriptorBufferInfo.self)
      }
      unsafe withUnsafePointer(to: &w) { unsafe core_vkUpdateDescriptorSets(device, 1, $0, 0, nil) }
    }
  }
}

// MARK: Samplers with a conversion

/// A sampler Y'CbCr conversion is a feature the layer lacks (`samplerYcbcrConversion` is false).
func core_vkCreateSamplerYcbcrConversion(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkSamplerYcbcrConversionCreateInfo>?,
                                         _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                                         _ pYcbcrConversion: UnsafeMutablePointer<VkSamplerYcbcrConversion?>?) -> VkResult
{
  say("unsupported: a sampler Y'CbCr conversion")
  return VK_ERROR_FEATURE_NOT_PRESENT
}

func core_vkDestroySamplerYcbcrConversion(_ device: VkDevice?, _ ycbcrConversion: VkSamplerYcbcrConversion?,
                                          _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {}

// MARK: Memory

/// Fills the VkMemoryDedicatedRequirements of a memory requirements chain: a resource's memory is the device's and is bound
/// whole, so a dedicated allocation is never asked for, and never preferred.
func fillDedicatedRequirements(_ chain: UnsafeMutableRawPointer?) {
  var next = unsafe chain
  while let q = unsafe next {
    if unsafe chainType(q) == VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS {
      let s = unsafe q.assumingMemoryBound(to: VkMemoryDedicatedRequirements.self)
      unsafe s.pointee.prefersDedicatedAllocation = 0
      unsafe s.pointee.requiresDedicatedAllocation = 0
    }
    unsafe next = unsafe chainNext(q)
  }
}

func core_vkGetDeviceMemoryCommitment(_ device: VkDevice?, _ memory: VkDeviceMemory?, _ pCommittedMemoryInBytes: UnsafeMutablePointer<VkDeviceSize>?) {
  // No memory type is lazily allocated: all of an allocation is committed.
  guard let m = unsafe Handle.get(memory, MemoryObject.self) else { return }
  unsafe pCommittedMemoryInBytes?.pointee = VkDeviceSize(m.gpu.size)
}

func core_vkGetDeviceMemoryOpaqueCaptureAddress(_ device: VkDevice?, _ pInfo: UnsafePointer<VkDeviceMemoryOpaqueCaptureAddressInfo>?) -> UInt64 { 0 }

func core_vkGetBufferOpaqueCaptureAddress(_ device: VkDevice?, _ pInfo: UnsafePointer<VkBufferDeviceAddressInfo>?) -> UInt64 { 0 }

/// The requirements of a buffer the create info describes, without making it (VK_KHR_maintenance4's, core in 1.3): it is made, asked
/// and destroyed.
func core_vkGetDeviceBufferMemoryRequirements(_ device: VkDevice?, _ pInfo: UnsafePointer<VkDeviceBufferMemoryRequirements>?,
                                              _ pMemoryRequirements: UnsafeMutablePointer<VkMemoryRequirements2>?)
{
  guard let i = unsafe pInfo, let out = unsafe pMemoryRequirements else { return }
  var buffer: VkBuffer?
  guard unsafe core_vkCreateBuffer(device, unsafe i.pointee.pCreateInfo, nil, &buffer) == VK_SUCCESS else { return }
  var info = unsafe VkBufferMemoryRequirementsInfo2()
  unsafe info.sType = VK_STRUCTURE_TYPE_BUFFER_MEMORY_REQUIREMENTS_INFO_2
  unsafe info.buffer = unsafe buffer
  unsafe withUnsafePointer(to: &info) { unsafe core_vkGetBufferMemoryRequirements2(device, $0, out) }
  unsafe core_vkDestroyBuffer(device, buffer, nil)
}

func core_vkGetDeviceImageMemoryRequirements(_ device: VkDevice?, _ pInfo: UnsafePointer<VkDeviceImageMemoryRequirements>?,
                                             _ pMemoryRequirements: UnsafeMutablePointer<VkMemoryRequirements2>?)
{
  guard let i = unsafe pInfo, let out = unsafe pMemoryRequirements else { return }
  var image: VkImage?
  guard unsafe core_vkCreateImage(device, unsafe i.pointee.pCreateInfo, nil, &image) == VK_SUCCESS else { return }
  var info = unsafe VkImageMemoryRequirementsInfo2()
  unsafe info.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_REQUIREMENTS_INFO_2
  unsafe info.image = unsafe image
  unsafe withUnsafePointer(to: &info) { unsafe core_vkGetImageMemoryRequirements2(device, $0, out) }
  unsafe core_vkDestroyImage(device, image, nil)
}

func core_vkGetDeviceImageSparseMemoryRequirements(_ device: VkDevice?, _ pInfo: UnsafePointer<VkDeviceImageMemoryRequirements>?,
                                                   _ pSparseMemoryRequirementCount: UnsafeMutablePointer<UInt32>?,
                                                   _ pSparseMemoryRequirements: UnsafeMutablePointer<VkSparseImageMemoryRequirements2>?)
{
  guard let i = unsafe pInfo, let pCount = unsafe pSparseMemoryRequirementCount else { return }
  var image: VkImage?
  guard unsafe core_vkCreateImage(device, unsafe i.pointee.pCreateInfo, nil, &image) == VK_SUCCESS else {
    unsafe pCount.pointee = 0
    return
  }
  var info = unsafe VkImageSparseMemoryRequirementsInfo2()
  unsafe info.sType = VK_STRUCTURE_TYPE_IMAGE_SPARSE_MEMORY_REQUIREMENTS_INFO_2
  unsafe info.image = unsafe image
  unsafe withUnsafePointer(to: &info) { unsafe core_vkGetImageSparseMemoryRequirements2(device, $0, pCount, pSparseMemoryRequirements) }
  unsafe core_vkDestroyImage(device, image, nil)
}

/// Where a subresource is in an image's memory as the layer states it: the mip levels of a layer one after another, each layer after
/// the one before, every row tightly packed (an image's memory is the device's, and nothing maps one).
func core_vkGetImageSubresourceLayout(_ device: VkDevice?, _ image: VkImage?, _ pSubresource: UnsafePointer<VkImageSubresource>?,
                                      _ pLayout: UnsafeMutablePointer<VkSubresourceLayout>?)
{
  guard let i = unsafe Handle.get(image, ImageObject.self), let s = unsafe pSubresource, let out = unsafe pLayout else { return }
  let d = i.image.descriptor
  var layer: UInt64 = 0
  for level in 0..<d.mipLevels { layer += UInt64(d.byteSize(mip: level)) }
  var offset = UInt64(unsafe s.pointee.arrayLayer) * layer
  for level in 0..<min(unsafe s.pointee.mipLevel, d.mipLevels) { offset += UInt64(d.byteSize(mip: level)) }
  let e = d.mipExtent(min(unsafe s.pointee.mipLevel, max(d.mipLevels, 1) - 1))
  let block = d.format.texelBlock
  let rowBlocks = (Int(e.width) + block.width - 1) / max(block.width, 1)
  let rows = (Int(e.height) + block.height - 1) / max(block.height, 1)
  let rowPitch = UInt64(rowBlocks * block.bytes)
  unsafe out.pointee = VkSubresourceLayout(
    offset: offset, size: UInt64(d.byteSize(mip: min(unsafe s.pointee.mipLevel, max(d.mipLevels, 1) - 1))), rowPitch: rowPitch,
    arrayPitch: layer, depthPitch: rowPitch * UInt64(rows))
}

// MARK: Queries

/// Queries start fresh when the pool is made and each write replaces its slot (vkCmdResetQueryPool is the same): there is nothing
/// to reset from the host either.
func core_vkResetQueryPool(_ device: VkDevice?, _ queryPool: VkQueryPool?, _ firstQuery: UInt32, _ queryCount: UInt32) {}

/// The core reads query results on the host (`GPUDevice.results`); it has no copy of them into a buffer.
func core_vkCmdCopyQueryPoolResults(_ commandBuffer: VkCommandBuffer?, _ queryPool: VkQueryPool?, _ firstQuery: UInt32, _ queryCount: UInt32,
                                    _ dstBuffer: VkBuffer?, _ dstOffset: VkDeviceSize, _ stride: VkDeviceSize, _ flags: VkQueryResultFlags)
{
  unsafe Handle.get(commandBuffer, CommandBufferObject.self)?.fail(VK_ERROR_FEATURE_NOT_PRESENT, "vkCmdCopyQueryPoolResults")
}

func core_vkGetRenderAreaGranularity(_ device: VkDevice?, _ renderPass: VkRenderPass?, _ pGranularity: UnsafeMutablePointer<VkExtent2D>?) {
  unsafe pGranularity?.pointee = VkExtent2D(width: 1, height: 1)
}

// MARK: State a pipeline of the layer doesn't take as dynamic

// A pipeline refuses these states as dynamic, so no valid recording reaches the command; one that does fails its buffer.

private func unsupportedState(_ commandBuffer: VkCommandBuffer?, _ what: String) {
  unsafe Handle.get(commandBuffer, CommandBufferObject.self)?.fail(VK_ERROR_FEATURE_NOT_PRESENT, "dynamic state: \(what)")
}

func core_vkCmdSetCullMode(_ commandBuffer: VkCommandBuffer?, _ cullMode: VkCullModeFlags) { unsafe unsupportedState(commandBuffer, "cull mode") }
func core_vkCmdSetFrontFace(_ commandBuffer: VkCommandBuffer?, _ frontFace: VkFrontFace) { unsafe unsupportedState(commandBuffer, "front face") }
func core_vkCmdSetPrimitiveTopology(_ commandBuffer: VkCommandBuffer?, _ primitiveTopology: VkPrimitiveTopology) {
  unsafe unsupportedState(commandBuffer, "primitive topology")
}
func core_vkCmdSetViewportWithCount(_ commandBuffer: VkCommandBuffer?, _ viewportCount: UInt32, _ pViewports: UnsafePointer<VkViewport>?) {
  unsafe unsupportedState(commandBuffer, "viewport with count")
}
func core_vkCmdSetScissorWithCount(_ commandBuffer: VkCommandBuffer?, _ scissorCount: UInt32, _ pScissors: UnsafePointer<VkRect2D>?) {
  unsafe unsupportedState(commandBuffer, "scissor with count")
}
func core_vkCmdSetDepthTestEnable(_ commandBuffer: VkCommandBuffer?, _ depthTestEnable: VkBool32) { unsafe unsupportedState(commandBuffer, "depth test enable") }
func core_vkCmdSetDepthWriteEnable(_ commandBuffer: VkCommandBuffer?, _ depthWriteEnable: VkBool32) { unsafe unsupportedState(commandBuffer, "depth write enable") }
func core_vkCmdSetDepthCompareOp(_ commandBuffer: VkCommandBuffer?, _ depthCompareOp: VkCompareOp) { unsafe unsupportedState(commandBuffer, "depth compare op") }
func core_vkCmdSetDepthBoundsTestEnable(_ commandBuffer: VkCommandBuffer?, _ depthBoundsTestEnable: VkBool32) {
  unsafe unsupportedState(commandBuffer, "depth bounds test enable")
}
func core_vkCmdSetStencilTestEnable(_ commandBuffer: VkCommandBuffer?, _ stencilTestEnable: VkBool32) { unsafe unsupportedState(commandBuffer, "stencil test enable") }
func core_vkCmdSetStencilOp(_ commandBuffer: VkCommandBuffer?, _ faceMask: VkStencilFaceFlags, _ failOp: VkStencilOp, _ passOp: VkStencilOp,
                            _ depthFailOp: VkStencilOp, _ compareOp: VkCompareOp)
{
  unsafe unsupportedState(commandBuffer, "stencil op")
}
func core_vkCmdSetRasterizerDiscardEnable(_ commandBuffer: VkCommandBuffer?, _ rasterizerDiscardEnable: VkBool32) {
  unsafe unsupportedState(commandBuffer, "rasterizer discard enable")
}
func core_vkCmdSetDepthBiasEnable(_ commandBuffer: VkCommandBuffer?, _ depthBiasEnable: VkBool32) { unsafe unsupportedState(commandBuffer, "depth bias enable") }
func core_vkCmdSetPrimitiveRestartEnable(_ commandBuffer: VkCommandBuffer?, _ primitiveRestartEnable: VkBool32) {
  unsafe unsupportedState(commandBuffer, "primitive restart enable")
}

/// Binds as vkCmdBindVertexBuffers does; the strides come from the pipeline (a stride given here is the dynamic state it
/// doesn't take), and the sizes only bound the range a shader may read.
func core_vkCmdBindVertexBuffers2(_ commandBuffer: VkCommandBuffer?, _ firstBinding: UInt32, _ bindingCount: UInt32,
                                  _ pBuffers: UnsafePointer<VkBuffer?>?, _ pOffsets: UnsafePointer<VkDeviceSize>?,
                                  _ pSizes: UnsafePointer<VkDeviceSize>?, _ pStrides: UnsafePointer<VkDeviceSize>?)
{
  if unsafe pStrides != nil {
    unsafe unsupportedState(commandBuffer, "vertex binding strides")
    return
  }
  unsafe core_vkCmdBindVertexBuffers(commandBuffer, firstBinding, bindingCount, pBuffers, pOffsets)
  // A size given bounds what the shader may read from the buffer.
  if let sizes = unsafe pSizes, let b = unsafe Handle.get(commandBuffer, CommandBufferObject.self),
    Int(firstBinding) + Int(bindingCount) <= b.vertexRanges.count
  {
    for i in 0..<Int(bindingCount) where unsafe sizes[i] != VK_WHOLE_SIZE {
      b.vertexRanges[Int(firstBinding) + i] = min(b.vertexRanges[Int(firstBinding) + i], unsafe sizes[i])
    }
  }
}
