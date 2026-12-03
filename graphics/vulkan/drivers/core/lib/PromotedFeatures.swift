// SPDX-License-Identifier: BSD-3-Clause

// The features and properties of Vulkan 1.1 to 1.3, said once (D174 amendment, step 5): the aggregate structures
// (`VkPhysicalDeviceVulkan11Features`...) and the structures they gather are filled from the same values, so a program that
// asks both gets one answer. A feature the layer lacks is clear; a limit it has no number for is zero.

import GPUCore
import TDVulkan

private func flag(_ v: Bool) -> VkBool32 { v ? 1 : 0 }

/// Every byte of `s` clear, padding too: a structure the layer fills is the same bytes whatever was there.
/// `m` written over the structure at `q`, every byte (the structure's own padding included: a padding byte the application filled would stay).
func storeWhole<T>(_ m: T, at q: UnsafeMutableRawPointer) { unsafe withUnsafeBytes(of: m) { unsafe q.copyMemory(from: $0.baseAddress!, byteCount: $0.count) } }

private func zeroBytes<T>(_ s: inout T) { unsafe withUnsafeMutableBytes(of: &s) { unsafe $0.initializeMemory(as: UInt8.self, repeating: 0) } }

/// What the device has of `VkPhysicalDeviceVulkan11Features`.
func vulkan11Features(_ d: DeviceFeatures) -> VkPhysicalDeviceVulkan11Features {
  var s = unsafe VkPhysicalDeviceVulkan11Features()
  unsafe zeroBytes(&s)
  unsafe s.multiview = flag(d.multiview)
  unsafe s.shaderDrawParameters = flag(d.shaderDrawParameters)
  return unsafe s
}

func vulkan12Features(_ d: DeviceFeatures) -> VkPhysicalDeviceVulkan12Features {
  var s = unsafe VkPhysicalDeviceVulkan12Features()
  unsafe zeroBytes(&s)
  unsafe s.bufferDeviceAddress = 1
  unsafe s.timelineSemaphore = 1
  // The host resets a pool's queries (they have no result until a submitted buffer writes them).
  unsafe s.hostQueryReset = 1
  unsafe s.drawIndirectCount = flag(d.drawIndirectCount)
  unsafe s.samplerMirrorClampToEdge = flag(d.samplerMirrorClampToEdge)
  unsafe s.shaderFloat16 = flag(d.shaderFloat16)
  unsafe s.shaderInt8 = flag(d.shaderInt8)
  unsafe s.shaderBufferInt64Atomics = flag(d.shaderAtomic64)
  // ViewportIndex and Layer from the vertex and tessellation evaluation stages.
  unsafe s.shaderOutputViewportIndex = flag(d.shaderOutputViewportIndex && d.multiViewport)
  unsafe s.shaderOutputLayer = flag(d.shaderViewportIndexLayer)
  // A framebuffer made without views, whose views a begin brings (RenderPass.swift).
  unsafe s.imagelessFramebuffer = 1
  // The layer ignores image layouts (the core tracks what an image is used for), so the depth-only and stencil-only ones work as
  // the others do.
  unsafe s.separateDepthStencilLayouts = 1
  // The lowering reads a buffer through the layout the module's Offset and ArrayStride decorations give, whichever the block.
  unsafe s.uniformBufferStandardLayout = 1
  // The compiler's subgroup operations take any lane, from a value that differs between lanes, and 8, 16 and 64-bit integers and
  // 16-bit floats (a 64-bit float has no subgroup operation).
  unsafe s.subgroupBroadcastDynamicId = flag(d.subgroupOperations)
  unsafe s.shaderSubgroupExtendedTypes = flag(d.subgroupOperations && !d.shaderFloat64)
  unsafe s.vulkanMemoryModel = flag(d.vulkanMemoryModel)
  unsafe s.vulkanMemoryModelDeviceScope = flag(d.vulkanMemoryModel && d.vulkanMemoryModelDeviceScope)
  return unsafe s
}

func vulkan13Features(_ d: DeviceFeatures) -> VkPhysicalDeviceVulkan13Features {
  var s = unsafe VkPhysicalDeviceVulkan13Features()
  unsafe zeroBytes(&s)
  unsafe s.dynamicRendering = 1
  unsafe s.synchronization2 = 1
  unsafe s.privateData = 1
  unsafe s.shaderDemoteToHelperInvocation = flag(d.shaderDemoteToHelperInvocation)
  unsafe s.shaderTerminateInvocation = flag(d.shaderTerminateInvocation)
  unsafe s.shaderZeroInitializeWorkgroupMemory = flag(d.shaderZeroInitializeWorkgroupMemory)
  unsafe s.shaderIntegerDotProduct = flag(d.shaderIntegerDotProduct)
  unsafe s.subgroupSizeControl = flag(d.subgroupSizeControl && d.subgroupOperations)
  unsafe s.computeFullSubgroups = flag(d.computeFullSubgroups && d.subgroupSizeControl && d.subgroupOperations)
  // A pipeline's creation never has to wait to compile: the cache is read and written without a lock of its own (the layer's
  // pipelines are made as the call runs), and the flags that ask for no compile or an early return are honoured (Pipelines.swift).
  unsafe s.pipelineCreationCacheControl = 1
  unsafe s.maintenance4 = 1
  unsafe s.inlineUniformBlock = 1
  // Fetches are checked by the lowering, and the hardware bounds a storage image's own accesses (lowering's RobustImages.swift).
  unsafe s.robustImageAccess = 1
  return unsafe s
}

/// A features structure promoted into 1.1 to 1.3: the flags are the aggregate's, so a structure and the aggregate never differ.
@unsafe func promotedFeatureStructure(_ type: VkStructureType) -> FeatureStructure? {
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_16BIT_STORAGE_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDevice16BitStorageFeatures>.size, flags: 4) { _, _ in }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_YCBCR_CONVERSION_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceSamplerYcbcrConversionFeatures>.size, flags: 1) { _, _ in }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROTECTED_MEMORY_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceProtectedMemoryFeatures>.size, flags: 1) { _, _ in }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VARIABLE_POINTERS_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceVariablePointersFeatures>.size, flags: 2) { _, _ in }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_8BIT_STORAGE_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDevice8BitStorageFeatures>.size, flags: 3) { _, _ in }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_ATOMIC_INT64_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceShaderAtomicInt64Features>.size, flags: 2) { q, d in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceShaderAtomicInt64Features.self).pointee.shaderBufferInt64Atomics =
        vulkan12Features(d).shaderBufferInt64Atomics
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_MEMORY_MODEL_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceVulkanMemoryModelFeatures>.size, flags: 3) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceVulkanMemoryModelFeatures.self)
      unsafe s.pointee.vulkanMemoryModel = vulkan12Features(d).vulkanMemoryModel
      unsafe s.pointee.vulkanMemoryModelDeviceScope = vulkan12Features(d).vulkanMemoryModelDeviceScope
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceDescriptorIndexingFeatures>.size, flags: 20) { _, _ in }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SCALAR_BLOCK_LAYOUT_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceScalarBlockLayoutFeatures>.size, flags: 1) { _, _ in }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_UNIFORM_BUFFER_STANDARD_LAYOUT_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceUniformBufferStandardLayoutFeatures>.size, flags: 1) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceUniformBufferStandardLayoutFeatures.self)
      unsafe s.pointee.uniformBufferStandardLayout = vulkan12Features(d).uniformBufferStandardLayout
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_SUBGROUP_EXTENDED_TYPES_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceShaderSubgroupExtendedTypesFeatures>.size, flags: 1) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceShaderSubgroupExtendedTypesFeatures.self)
      unsafe s.pointee.shaderSubgroupExtendedTypes = vulkan12Features(d).shaderSubgroupExtendedTypes
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SEPARATE_DEPTH_STENCIL_LAYOUTS_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceSeparateDepthStencilLayoutsFeatures>.size, flags: 1) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceSeparateDepthStencilLayoutsFeatures.self)
      unsafe s.pointee.separateDepthStencilLayouts = vulkan12Features(d).separateDepthStencilLayouts
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_HOST_QUERY_RESET_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceHostQueryResetFeatures>.size, flags: 1) { q, d in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceHostQueryResetFeatures.self).pointee.hostQueryReset = vulkan12Features(d).hostQueryReset
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGELESS_FRAMEBUFFER_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceImagelessFramebufferFeatures>.size, flags: 1) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceImagelessFramebufferFeatures.self)
      unsafe s.pointee.imagelessFramebuffer = vulkan12Features(d).imagelessFramebuffer
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRIVATE_DATA_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDevicePrivateDataFeatures>.size, flags: 1) { q, d in
      unsafe q.assumingMemoryBound(to: VkPhysicalDevicePrivateDataFeatures.self).pointee.privateData = vulkan13Features(d).privateData
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_TERMINATE_INVOCATION_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceShaderTerminateInvocationFeatures>.size, flags: 1) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceShaderTerminateInvocationFeatures.self)
      unsafe s.pointee.shaderTerminateInvocation = vulkan13Features(d).shaderTerminateInvocation
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PIPELINE_CREATION_CACHE_CONTROL_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDevicePipelineCreationCacheControlFeatures>.size, flags: 1) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDevicePipelineCreationCacheControlFeatures.self)
      unsafe s.pointee.pipelineCreationCacheControl = vulkan13Features(d).pipelineCreationCacheControl
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ZERO_INITIALIZE_WORKGROUP_MEMORY_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceZeroInitializeWorkgroupMemoryFeatures>.size, flags: 1) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceZeroInitializeWorkgroupMemoryFeatures.self)
      unsafe s.pointee.shaderZeroInitializeWorkgroupMemory = vulkan13Features(d).shaderZeroInitializeWorkgroupMemory
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_ROBUSTNESS_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceImageRobustnessFeatures>.size, flags: 1) { q, _ in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceImageRobustnessFeatures.self).pointee.robustImageAccess = 1
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceSubgroupSizeControlFeatures>.size, flags: 2) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceSubgroupSizeControlFeatures.self)
      unsafe s.pointee.subgroupSizeControl = vulkan13Features(d).subgroupSizeControl
      unsafe s.pointee.computeFullSubgroups = vulkan13Features(d).computeFullSubgroups
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_INLINE_UNIFORM_BLOCK_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceInlineUniformBlockFeatures>.size, flags: 2) { q, d in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceInlineUniformBlockFeatures.self).pointee.inlineUniformBlock =
        vulkan13Features(d).inlineUniformBlock
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_INTEGER_DOT_PRODUCT_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceShaderIntegerDotProductFeatures>.size, flags: 1) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceShaderIntegerDotProductFeatures.self)
      unsafe s.pointee.shaderIntegerDotProduct = vulkan13Features(d).shaderIntegerDotProduct
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_4_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceMaintenance4Features>.size, flags: 1) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceMaintenance4Features.self)
      unsafe s.pointee.maintenance4 = vulkan13Features(d).maintenance4
    }
  }
  return nil
}

// MARK: Properties

/// FNV-1a over a string and a salt, spread over 16 bytes: the layer's UUIDs, the same on every run for the same device.
private func uuidBytes(_ s: String, salt: UInt64) -> [UInt8] {
  var out = [UInt8](repeating: 0, count: 16)
  var h: UInt64 = 0xcbf2_9ce4_8422_2325 ^ salt
  var i = 0
  for b in s.utf8 {
    h = (h ^ UInt64(b)) &* 0x100_0000_01b3
    out[i & 15] ^= UInt8(truncatingIfNeeded: h >> UInt64((i & 7) * 8))
    i += 1
  }
  for k in 0..<16 {
    h = (h ^ UInt64(out[k])) &* 0x100_0000_01b3
    out[k] = UInt8(truncatingIfNeeded: h >> 24)
  }
  return out
}

/// `s` into a fixed char array, cut to leave the terminator, the rest zero.
private func copyName(_ s: String, into raw: UnsafeMutableRawBufferPointer) {
  unsafe raw.initializeMemory(as: UInt8.self, repeating: 0)
  var k = 0
  for b in s.utf8 where k < raw.count - 1 {
    unsafe raw[k] = b
    k += 1
  }
}

func vulkan11Properties(_ gpu: any GPUDevice) -> VkPhysicalDeviceVulkan11Properties {
  let l = gpu.limits
  var s = unsafe VkPhysicalDeviceVulkan11Properties()
  unsafe zeroBytes(&s)
  let device = uuidBytes(gpu.name, salt: 1)
  let driver = uuidBytes("VectraOS Vulkan layer", salt: 2)
  unsafe withUnsafeMutableBytes(of: &s.deviceUUID) { raw in for k in 0..<16 { unsafe raw[k] = device[k] } }
  unsafe withUnsafeMutableBytes(of: &s.driverUUID) { raw in for k in 0..<16 { unsafe raw[k] = driver[k] } }
  // No LUID: the device is not one a host names that way.
  unsafe s.deviceLUIDValid = 0
  unsafe s.deviceNodeMask = 0
  var size: UInt32 = 0
  var stages: UInt32 = 0
  var ops: UInt32 = 0
  fillSubgroupProperties(&size, &stages, &ops, l)
  unsafe s.subgroupSize = size
  unsafe s.subgroupSupportedStages = VkShaderStageFlags(stages)
  unsafe s.subgroupSupportedOperations = VkSubgroupFeatureFlags(ops)
  unsafe s.subgroupQuadOperationsInAllStages = 0
  unsafe s.pointClippingBehavior = VK_POINT_CLIPPING_BEHAVIOR_ALL_CLIP_PLANES
  unsafe s.maxMultiviewViewCount = l.features.multiview ? l.maxMultiviewViews : 0
  unsafe s.maxMultiviewInstanceIndex = l.features.multiview ? 0x7FFF_FFFF : 0
  unsafe s.protectedNoFault = 0
  unsafe s.maxPerSetDescriptors = maxPerSetDescriptors(l)
  unsafe s.maxMemoryAllocationSize = 1 << 30
  return unsafe s
}

func vulkan12Properties(_ gpu: any GPUDevice) -> VkPhysicalDeviceVulkan12Properties {
  let l = gpu.limits
  var s = unsafe VkPhysicalDeviceVulkan12Properties()
  unsafe zeroBytes(&s)
  // The layer has no VkDriverId of its own (the registry is Khronos's) and has passed no conformance run: the id is none and the
  // conformance version zero.
  unsafe s.driverID = VkDriverId(rawValue: 0)
  unsafe withUnsafeMutableBytes(of: &s.driverName) { unsafe copyName(gpu.backend == "mali" ? "VectraOS Mali" : "VectraOS Vulkan layer", into: $0) }
  unsafe withUnsafeMutableBytes(of: &s.driverInfo) { unsafe copyName("VectraOS Vulkan layer 1, over the core's \(gpu.backend) backend", into: unsafe $0) }
  unsafe s.conformanceVersion = VkConformanceVersion(major: 0, minor: 0, subminor: 0, patch: 0)
  unsafe s.denormBehaviorIndependence = VK_SHADER_FLOAT_CONTROLS_INDEPENDENCE_NONE
  unsafe s.roundingModeIndependence = VK_SHADER_FLOAT_CONTROLS_INDEPENDENCE_NONE
  if l.features.depthStencilResolve {
    unsafe s.supportedDepthResolveModes = VkResolveModeFlags(VK_RESOLVE_MODE_SAMPLE_ZERO_BIT.rawValue)
    unsafe s.supportedStencilResolveModes = VkResolveModeFlags(VK_RESOLVE_MODE_SAMPLE_ZERO_BIT.rawValue)
  }
  unsafe s.maxTimelineSemaphoreValueDifference = 0x7FFF_FFFF
  unsafe s.framebufferIntegerColorSampleCounts = VkSampleCountFlags(VK_SAMPLE_COUNT_1_BIT.rawValue)
  return unsafe s
}

func vulkan13Properties(_ gpu: any GPUDevice) -> VkPhysicalDeviceVulkan13Properties {
  let l = gpu.limits
  var s = unsafe VkPhysicalDeviceVulkan13Properties()
  unsafe zeroBytes(&s)
  var size: UInt32 = 0
  var stages: UInt32 = 0
  var ops: UInt32 = 0
  fillSubgroupProperties(&size, &stages, &ops, l)
  // The sizes a pipeline may require: the one size, or the host's range.
  let sizes = l.features.subgroupSizeControl ? l.requiredSubgroupSizes : size...size
  unsafe s.minSubgroupSize = sizes.lowerBound
  unsafe s.maxSubgroupSize = sizes.upperBound
  unsafe s.maxComputeWorkgroupSubgroups = 256 / max(sizes.lowerBound, 1)
  // A compute pipeline may require the one size the device has.
  if l.features.subgroupSizeControl && l.features.subgroupOperations {
    unsafe s.requiredSubgroupSizeStages = VkShaderStageFlags(VK_SHADER_STAGE_COMPUTE_BIT.rawValue)
  }
  // Texel buffers: the alignment is the device's, for every texel size.
  unsafe s.storageTexelBufferOffsetAlignmentBytes = 16
  unsafe s.uniformTexelBufferOffsetAlignmentBytes = 16
  unsafe s.maxBufferSize = maxBufferSize
  // Inline uniform blocks: data in the set's record (Descriptors.swift). The update-after-bind limits are the same numbers (no block is updated after bind, so the least is all that is asked)..
  unsafe s.maxInlineUniformBlockSize = maxInlineUniformBlockSize
  unsafe s.maxPerStageDescriptorInlineUniformBlocks = maxInlineUniformBlocks
  unsafe s.maxDescriptorSetInlineUniformBlocks = maxInlineUniformBlocks
  unsafe s.maxPerStageDescriptorUpdateAfterBindInlineUniformBlocks = maxInlineUniformBlocks
  unsafe s.maxDescriptorSetUpdateAfterBindInlineUniformBlocks = maxInlineUniformBlocks
  unsafe s.maxInlineUniformTotalSize = maxInlineUniformTotalSize
  return unsafe s
}

/// Fills a properties structure of 1.1 to 1.3 (or the aggregate) from the three the device has. True where it was one.
func fillPromotedProperties(_ q: UnsafeMutableRawPointer, _ type: VkStructureType, _ gpu: any GPUDevice) -> Bool {
  let v11 = unsafe vulkan11Properties(gpu)
  let v12 = unsafe vulkan12Properties(gpu)
  let v13 = unsafe vulkan13Properties(gpu)
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceVulkan11Properties.self)
    var m = unsafe v11
    unsafe m.sType = unsafe s.pointee.sType
    unsafe m.pNext = unsafe s.pointee.pNext
    unsafe storeWhole(m, at: q)
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceVulkan12Properties.self)
    var m = unsafe v12
    unsafe m.sType = unsafe s.pointee.sType
    unsafe m.pNext = unsafe s.pointee.pNext
    unsafe storeWhole(m, at: q)
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceVulkan13Properties.self)
    var m = unsafe v13
    unsafe m.sType = unsafe s.pointee.sType
    unsafe m.pNext = unsafe s.pointee.pNext
    unsafe storeWhole(m, at: q)
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceIDProperties.self)
    unsafe s.pointee.deviceUUID = v11.deviceUUID
    unsafe s.pointee.driverUUID = v11.driverUUID
    unsafe s.pointee.deviceLUID = v11.deviceLUID
    unsafe s.pointee.deviceNodeMask = v11.deviceNodeMask
    unsafe s.pointee.deviceLUIDValid = v11.deviceLUIDValid
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceSubgroupProperties.self)
    unsafe s.pointee.subgroupSize = v11.subgroupSize
    unsafe s.pointee.supportedStages = v11.subgroupSupportedStages
    unsafe s.pointee.supportedOperations = v11.subgroupSupportedOperations
    unsafe s.pointee.quadOperationsInAllStages = v11.subgroupQuadOperationsInAllStages
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_POINT_CLIPPING_PROPERTIES {
    unsafe q.assumingMemoryBound(to: VkPhysicalDevicePointClippingProperties.self).pointee.pointClippingBehavior = v11.pointClippingBehavior
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MULTIVIEW_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceMultiviewProperties.self)
    unsafe s.pointee.maxMultiviewViewCount = v11.maxMultiviewViewCount
    unsafe s.pointee.maxMultiviewInstanceIndex = v11.maxMultiviewInstanceIndex
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROTECTED_MEMORY_PROPERTIES {
    unsafe q.assumingMemoryBound(to: VkPhysicalDeviceProtectedMemoryProperties.self).pointee.protectedNoFault = v11.protectedNoFault
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_3_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceMaintenance3Properties.self)
    unsafe s.pointee.maxPerSetDescriptors = v11.maxPerSetDescriptors
    unsafe s.pointee.maxMemoryAllocationSize = v11.maxMemoryAllocationSize
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceDriverProperties.self)
    unsafe s.pointee.driverID = v12.driverID
    unsafe s.pointee.driverName = v12.driverName
    unsafe s.pointee.driverInfo = v12.driverInfo
    unsafe s.pointee.conformanceVersion = v12.conformanceVersion
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FLOAT_CONTROLS_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceFloatControlsProperties.self)
    unsafe s.pointee.denormBehaviorIndependence = v12.denormBehaviorIndependence
    unsafe s.pointee.roundingModeIndependence = v12.roundingModeIndependence
    unsafe s.pointee.shaderSignedZeroInfNanPreserveFloat16 = 0
    unsafe s.pointee.shaderSignedZeroInfNanPreserveFloat32 = 0
    unsafe s.pointee.shaderSignedZeroInfNanPreserveFloat64 = 0
    unsafe s.pointee.shaderDenormPreserveFloat16 = 0
    unsafe s.pointee.shaderDenormPreserveFloat32 = 0
    unsafe s.pointee.shaderDenormPreserveFloat64 = 0
    unsafe s.pointee.shaderDenormFlushToZeroFloat16 = 0
    unsafe s.pointee.shaderDenormFlushToZeroFloat32 = 0
    unsafe s.pointee.shaderDenormFlushToZeroFloat64 = 0
    unsafe s.pointee.shaderRoundingModeRTEFloat16 = 0
    unsafe s.pointee.shaderRoundingModeRTEFloat32 = 0
    unsafe s.pointee.shaderRoundingModeRTEFloat64 = 0
    unsafe s.pointee.shaderRoundingModeRTZFloat16 = 0
    unsafe s.pointee.shaderRoundingModeRTZFloat32 = 0
    unsafe s.pointee.shaderRoundingModeRTZFloat64 = 0
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_INDEXING_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceDescriptorIndexingProperties.self)
    // The layer has no descriptor indexing: everything an update-after-bind pool could hold is none.
    let type = unsafe s.pointee.sType
    let next = unsafe s.pointee.pNext
    unsafe s.pointee = VkPhysicalDeviceDescriptorIndexingProperties()
    unsafe s.pointee.sType = type
    unsafe s.pointee.pNext = next
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DEPTH_STENCIL_RESOLVE_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceDepthStencilResolveProperties.self)
    unsafe s.pointee.supportedDepthResolveModes = v12.supportedDepthResolveModes
    unsafe s.pointee.supportedStencilResolveModes = v12.supportedStencilResolveModes
    unsafe s.pointee.independentResolveNone = v12.independentResolveNone
    unsafe s.pointee.independentResolve = v12.independentResolve
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SAMPLER_FILTER_MINMAX_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceSamplerFilterMinmaxProperties.self)
    unsafe s.pointee.filterMinmaxSingleComponentFormats = v12.filterMinmaxSingleComponentFormats
    unsafe s.pointee.filterMinmaxImageComponentMapping = v12.filterMinmaxImageComponentMapping
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_PROPERTIES {
    unsafe q.assumingMemoryBound(to: VkPhysicalDeviceTimelineSemaphoreProperties.self).pointee.maxTimelineSemaphoreValueDifference =
      v12.maxTimelineSemaphoreValueDifference
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceSubgroupSizeControlProperties.self)
    unsafe s.pointee.minSubgroupSize = v13.minSubgroupSize
    unsafe s.pointee.maxSubgroupSize = v13.maxSubgroupSize
    unsafe s.pointee.maxComputeWorkgroupSubgroups = v13.maxComputeWorkgroupSubgroups
    unsafe s.pointee.requiredSubgroupSizeStages = v13.requiredSubgroupSizeStages
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_INLINE_UNIFORM_BLOCK_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceInlineUniformBlockProperties.self)
    unsafe s.pointee.maxInlineUniformBlockSize = v13.maxInlineUniformBlockSize
    unsafe s.pointee.maxPerStageDescriptorInlineUniformBlocks = v13.maxPerStageDescriptorInlineUniformBlocks
    unsafe s.pointee.maxPerStageDescriptorUpdateAfterBindInlineUniformBlocks = v13.maxPerStageDescriptorUpdateAfterBindInlineUniformBlocks
    unsafe s.pointee.maxDescriptorSetInlineUniformBlocks = v13.maxDescriptorSetInlineUniformBlocks
    unsafe s.pointee.maxDescriptorSetUpdateAfterBindInlineUniformBlocks = v13.maxDescriptorSetUpdateAfterBindInlineUniformBlocks
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TEXEL_BUFFER_ALIGNMENT_PROPERTIES {
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceTexelBufferAlignmentProperties.self)
    unsafe s.pointee.storageTexelBufferOffsetAlignmentBytes = v13.storageTexelBufferOffsetAlignmentBytes
    unsafe s.pointee.storageTexelBufferOffsetSingleTexelAlignment = v13.storageTexelBufferOffsetSingleTexelAlignment
    unsafe s.pointee.uniformTexelBufferOffsetAlignmentBytes = v13.uniformTexelBufferOffsetAlignmentBytes
    unsafe s.pointee.uniformTexelBufferOffsetSingleTexelAlignment = v13.uniformTexelBufferOffsetSingleTexelAlignment
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_4_PROPERTIES {
    unsafe q.assumingMemoryBound(to: VkPhysicalDeviceMaintenance4Properties.self).pointee.maxBufferSize = v13.maxBufferSize
  } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_INTEGER_DOT_PRODUCT_PROPERTIES {
    // None of the dot products is accelerated.
    let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceShaderIntegerDotProductProperties.self)
    let type = unsafe s.pointee.sType
    let next = unsafe s.pointee.pNext
    unsafe s.pointee = VkPhysicalDeviceShaderIntegerDotProductProperties()
    unsafe s.pointee.sType = type
    unsafe s.pointee.pNext = next
  } else {
    return false
  }
  return true
}
