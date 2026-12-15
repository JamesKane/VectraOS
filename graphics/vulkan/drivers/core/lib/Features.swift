// SPDX-License-Identifier: BSD-3-Clause

// The device's features and limits as Vulkan words them (D174 amendment, step 5): every flag is `DeviceFeatures`' or
// `DeviceLimits`', and a feature the core's device lacks is reported absent, never emulated. What Vulkan has that the
// core has no word for (16-bit storage, protected memory...) is absent.

import GPUCore
import TDVulkan

/// `VkPhysicalDeviceFeatures` for a device.
func fillFeatures(_ f: inout VkPhysicalDeviceFeatures, _ gpu: any GPUDevice) {
  let d = gpu.limits.features
  f = VkPhysicalDeviceFeatures()
  func b(_ v: Bool) -> VkBool32 { v ? 1 : 0 }
  // Every buffer access the layer lowers is bounded when the device asks for it (Robust.swift of the lowering).
  f.robustBufferAccess = 1
  f.fullDrawIndexUint32 = b(d.indexedDraw)
  f.imageCubeArray = b(d.cubeImages && d.arrayImages)
  f.independentBlend = b(d.independentBlend)
  f.geometryShader = b(d.geometryShader)
  f.tessellationShader = b(d.tessellation)
  f.sampleRateShading = b(d.sampleShading)
  f.dualSrcBlend = b(d.dualSourceBlend)
  f.logicOp = b(d.logicOps)
  f.multiDrawIndirect = b(d.indirectDraw)
  f.drawIndirectFirstInstance = b(d.indirectDraw)
  f.depthClamp = b(d.depthClamp)
  f.depthBiasClamp = b(d.depthBias)
  f.fillModeNonSolid = b(d.fillModeNonSolid)
  f.depthBounds = b(d.depthBounds)
  f.wideLines = b(d.wideLines)
  f.alphaToOne = b(d.alphaToOne)
  f.samplerAnisotropy = b(d.samplerAnisotropy)
  f.textureCompressionETC2 = b(d.compressedETC2)
  f.textureCompressionASTC_LDR = b(d.compressedASTC)
  f.textureCompressionBC = b(d.compressedBC)
  f.occlusionQueryPrecise = b(d.occlusionQueries)
  f.pipelineStatisticsQuery = b(d.pipelineStatisticsQueries)
  f.fragmentStoresAndAtomics = b(d.shaderAtomic32)
  f.shaderImageGatherExtended = b(d.shaderImageGatherExtended)
  f.shaderStorageImageExtendedFormats = b(d.shaderStorageImageExtendedFormats)
  f.shaderStorageImageReadWithoutFormat = b(d.shaderStorageImageReadWithoutFormat)
  f.shaderStorageImageWriteWithoutFormat = b(d.shaderStorageImageWriteWithoutFormat)
  // The heap's arrays and the set records are indexed at run time, as the lowering reads them.
  f.shaderUniformBufferArrayDynamicIndexing = 1
  f.shaderStorageBufferArrayDynamicIndexing = 1
  f.shaderSampledImageArrayDynamicIndexing = b(d.sampledImages)
  f.shaderStorageImageArrayDynamicIndexing = b(d.storageImages)
  f.shaderClipDistance = b(d.shaderClipDistance)
  f.shaderCullDistance = b(d.shaderCullDistance)
  f.shaderFloat64 = b(d.shaderFloat64)
  f.shaderInt64 = b(d.shaderInt64)
  f.shaderInt16 = b(d.shaderInt16)
  f.shaderResourceMinLod = b(d.shaderMinLod)
  f.multiViewport = b(d.multiViewport)
  f.sparseBinding = b(d.sparseBinding)
  f.sparseResidencyBuffer = b(d.sparseResidencyBuffer)
  f.sparseResidencyImage2D = b(d.sparseResidencyImage2D)
  f.sparseResidencyImage3D = b(d.sparseResidencyImage3D)
  f.sparseResidency2Samples = b(d.sparseResidency2Samples)
  f.sparseResidency4Samples = b(d.sparseResidency4Samples)
  f.sparseResidency8Samples = b(d.sparseResidency8Samples)
  f.sparseResidency16Samples = b(d.sparseResidency16Samples)
  f.sparseResidencyAliased = b(d.sparseResidencyAliased)
  f.shaderResourceResidency = b(d.shaderResourceResidency)
}

/// A features structure of a `pNext` chain: its size, and a function that fills it for a device (leaving its type and next
/// alone and every flag it has no feature for clear).
@unsafe struct FeatureStructure {
  var size: Int
  /// The VkBool32 flags after the header: the words that are flags, with no padding after them.
  var flags: Int
  var fill: (UnsafeMutableRawPointer, DeviceFeatures) -> Void
}

private func b32(_ v: Bool) -> VkBool32 { v ? 1 : 0 }

@unsafe func featureStructure(_ type: VkStructureType) -> FeatureStructure? {
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceVulkan11Features>.size, flags: 12) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceVulkan11Features.self)
      var m = unsafe vulkan11Features(d)
      unsafe m.sType = s.pointee.sType
      unsafe m.pNext = s.pointee.pNext
      unsafe storeWhole(m, at: q)
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceVulkan12Features>.size, flags: 47) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceVulkan12Features.self)
      var m = unsafe vulkan12Features(d)
      unsafe m.sType = s.pointee.sType
      unsafe m.pNext = s.pointee.pNext
      unsafe storeWhole(m, at: q)
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceVulkan13Features>.size, flags: 15) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceVulkan13Features.self)
      var m = unsafe vulkan13Features(d)
      unsafe m.sType = s.pointee.sType
      unsafe m.pNext = s.pointee.pNext
      unsafe storeWhole(m, at: q)
    }
  }
  if let z = unsafe promotedFeatureStructure(type) { return unsafe z }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_BUFFER_DEVICE_ADDRESS_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceBufferDeviceAddressFeatures>.size, flags: 3) { q, _ in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceBufferDeviceAddressFeatures.self).pointee.bufferDeviceAddress = 1
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceTimelineSemaphoreFeatures>.size, flags: 1) { q, _ in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceTimelineSemaphoreFeatures.self).pointee.timelineSemaphore = 1
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DYNAMIC_RENDERING_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceDynamicRenderingFeatures>.size, flags: 1) { q, _ in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceDynamicRenderingFeatures.self).pointee.dynamicRendering = 1
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SYNCHRONIZATION_2_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceSynchronization2Features>.size, flags: 1) { q, _ in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceSynchronization2Features.self).pointee.synchronization2 = 1
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MULTIVIEW_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceMultiviewFeatures>.size, flags: 3) { q, d in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceMultiviewFeatures.self).pointee.multiview = b32(d.multiview)
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_DRAW_PARAMETERS_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceShaderDrawParametersFeatures>.size, flags: 1) { q, d in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceShaderDrawParametersFeatures.self).pointee.shaderDrawParameters =
        b32(d.shaderDrawParameters)
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_FLOAT16_INT8_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceShaderFloat16Int8Features>.size, flags: 2) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceShaderFloat16Int8Features.self)
      unsafe s.pointee.shaderFloat16 = b32(d.shaderFloat16)
      unsafe s.pointee.shaderInt8 = b32(d.shaderInt8)
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_DEMOTE_TO_HELPER_INVOCATION_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceShaderDemoteToHelperInvocationFeatures>.size, flags: 1) { q, d in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceShaderDemoteToHelperInvocationFeatures.self).pointee
        .shaderDemoteToHelperInvocation = b32(d.shaderDemoteToHelperInvocation)
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CUSTOM_BORDER_COLOR_FEATURES_EXT {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceCustomBorderColorFeaturesEXT>.size, flags: 2) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceCustomBorderColorFeaturesEXT.self)
      unsafe s.pointee.customBorderColors = b32(d.customBorderColor)
      unsafe s.pointee.customBorderColorWithoutFormat = b32(d.customBorderColor)
    }
  }
  // The state a pipeline leaves to commands. The third set is the states a draw's descriptors hold: what changes the shaders (the
  // sample count the pass has, tessellation, the vertex stage's outputs) or what the hardware has no word for is not among them.
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_FEATURES_EXT {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceExtendedDynamicStateFeaturesEXT>.size, flags: 1) { q, d in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceExtendedDynamicStateFeaturesEXT.self).pointee.extendedDynamicState =
        b32(d.dynamicStates.contains(.state1))
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_2_FEATURES_EXT {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceExtendedDynamicState2FeaturesEXT>.size, flags: 3) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceExtendedDynamicState2FeaturesEXT.self)
      unsafe s.pointee.extendedDynamicState2 = b32(d.dynamicStates.contains(.state2))
      unsafe s.pointee.extendedDynamicState2LogicOp = b32(d.dynamicStates.contains(.logicOp) && d.logicOps)
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_3_FEATURES_EXT {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceExtendedDynamicState3FeaturesEXT>.size, flags: 31) { q, d in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceExtendedDynamicState3FeaturesEXT.self)
      let m = d.dynamicStates
      unsafe s.pointee.extendedDynamicState3DepthClampEnable = b32(m.contains(.depthClamp) && d.depthClamp)
      unsafe s.pointee.extendedDynamicState3PolygonMode = b32(m.contains(.polygonMode) && d.fillModeNonSolid)
      unsafe s.pointee.extendedDynamicState3SampleMask = b32(m.contains(.sampleMask) && d.multisample)
      unsafe s.pointee.extendedDynamicState3AlphaToCoverageEnable = b32(m.contains(.alphaToCoverage) && d.alphaToCoverage)
      unsafe s.pointee.extendedDynamicState3LogicOpEnable = b32(m.contains(.logicOpEnable) && d.logicOps)
      unsafe s.pointee.extendedDynamicState3ColorBlendEnable = b32(m.contains(.blendEnable) && d.generalBlend)
      unsafe s.pointee.extendedDynamicState3ColorBlendEquation = b32(m.contains(.blendEquation) && d.generalBlend)
      unsafe s.pointee.extendedDynamicState3ColorWriteMask = b32(m.contains(.writeMask) && d.generalBlend)
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_GLOBAL_PRIORITY_QUERY_FEATURES {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceGlobalPriorityQueryFeatures>.size, flags: 1) { q, _ in
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceGlobalPriorityQueryFeatures.self).pointee.globalPriorityQuery = 1
    }
  }
  if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_BUFFER_FEATURES_EXT {
    return unsafe FeatureStructure(size: MemoryLayout<VkPhysicalDeviceDescriptorBufferFeaturesEXT>.size, flags: 4) { q, _ in
      let s = unsafe q.assumingMemoryBound(to: VkPhysicalDeviceDescriptorBufferFeaturesEXT.self)
      unsafe s.pointee.descriptorBuffer = 1
      unsafe s.pointee.descriptorBufferImageLayoutIgnored = 1
    }
  }
  return nil
}

/// Fills the features structure at `q` (of the type it says): every flag clear but the ones the device has.
func fillFeatureStructure(_ q: UnsafeMutableRawPointer, _ gpu: any GPUDevice) {
  guard let s = unsafe featureStructure(unsafe chainType(q)) else { return }
  // Past the type and the next pointer, all flags: cleared, then set from the device.
  unsafe (q + 16).initializeMemory(as: UInt8.self, repeating: 0, count: s.size - 16)
  unsafe s.fill(q, gpu.limits.features)
}

/// Whether the features structure at `q` asks for nothing the device lacks.
func featureStructureWithin(_ q: UnsafeMutableRawPointer, _ gpu: any GPUDevice) -> Bool {
  guard let s = unsafe featureStructure(unsafe chainType(q)) else { return true }
  let have = unsafe UnsafeMutableRawPointer.allocate(byteCount: s.size, alignment: 16)
  defer { unsafe have.deallocate() }
  unsafe have.copyMemory(from: q, byteCount: 16)
  unsafe (have + 16).initializeMemory(as: UInt8.self, repeating: 0, count: s.size - 16)
  unsafe s.fill(have, gpu.limits.features)
  var at = 16
  let flags = unsafe s.flags
  while at + 4 <= 16 + 4 * flags {
    if unsafe q.load(fromByteOffset: at, as: UInt32.self) != 0 && have.load(fromByteOffset: at, as: UInt32.self) == 0 { return false }
    at += 4
  }
  return true
}

// MARK: Properties

/// The sample counts up to `most` (a power of two), as Vulkan's flag bits.
func sampleCountMask(_ most: UInt32) -> UInt32 { most <= 1 ? 1 : (most << 1) - 1 }

/// What the device's limits give of `VkPhysicalDeviceLimits`, past what the layer fixes itself.
func fillDeviceLimits(_ m: inout VkPhysicalDeviceLimits, _ l: DeviceLimits) {
  let f = l.features
  let dim = UInt32(max(l.maxImageDimension, 1))
  m.maxImageDimension1D = dim
  m.maxTexelBufferElements = l.maxTexelBufferElements
  m.maxImageDimension2D = dim
  m.maxImageDimension3D = f.volumeImages ? UInt32(max(l.maxImageDimension3D > 0 ? l.maxImageDimension3D : l.maxImageDimension, 1)) : 1
  m.maxImageDimensionCube = f.cubeImages ? dim : 1
  m.maxImageArrayLayers = f.arrayImages ? max(l.maxImageArrayLayers, 1) : 1
  m.maxSamplerAnisotropy = f.samplerAnisotropy ? max(l.maxAnisotropy, 1) : 1
  let samples = f.multisample ? sampleCountMask(l.maxSamples) : 1
  m.framebufferColorSampleCounts = samples
  m.framebufferDepthSampleCounts = f.depth || f.stencil ? samples : 1
  m.framebufferStencilSampleCounts = f.stencil ? samples : 1
  m.framebufferNoAttachmentsSampleCounts = samples
  m.sampledImageColorSampleCounts = samples
  m.sampledImageIntegerSampleCounts = samples
  m.sampledImageDepthSampleCounts = f.depth ? samples : 1
  m.sampledImageStencilSampleCounts = f.stencil ? samples : 1
  m.storageImageSampleCounts = samples
  m.maxColorAttachments = max(f.multipleColorAttachments ? l.maxColorAttachments : 1, 1)
  m.maxFragmentOutputAttachments = m.maxColorAttachments
  m.maxFragmentDualSrcAttachments = f.dualSourceBlend ? 1 : 0
  m.maxFramebufferLayers = m.maxImageArrayLayers
  m.maxFramebufferWidth = dim
  m.maxFramebufferHeight = dim
  m.lineWidthRange = (1, f.wideLines ? max(l.maxLineWidth, 1) : 1)
  m.lineWidthGranularity = f.wideLines ? 0.125 : 0
  m.maxTessellationPatchSize = f.tessellation ? l.maxPatchControlPoints : 0
  m.maxDrawIndirectCount = f.indirectDraw ? 1 << 20 : 1
  m.maxSamplerAllocationCount = l.heapSamplers
  m.timestampComputeAndGraphics = f.timestampQueries ? 1 : 0
  m.timestampPeriod = Float(l.timestampPeriodPicoseconds) / 1000
  m.maxSamplerLodBias = 15
  // Viewports: as many as the device has, the size and bounds where it says them.
  m.maxViewports = f.multiViewport ? max(l.maxViewports, 1) : 1
  if l.maxViewportWidth > 0 && l.maxViewportHeight > 0 { m.maxViewportDimensions = (l.maxViewportWidth, l.maxViewportHeight) }
  if l.viewportBoundsMax > l.viewportBoundsMin { m.viewportBoundsRange = (l.viewportBoundsMin, l.viewportBoundsMax) }
  if l.viewportSubPixelBits > 0 { m.viewportSubPixelBits = l.viewportSubPixelBits }
  m.sparseAddressSpaceSize = f.sparseBinding ? l.sparseAddressSpaceSize : 0
  // What a feature brings with it that the core has no word for: the numbers the specification makes the least of each, which
  // every device with the feature has.
  if f.sampleShading {
    m.minInterpolationOffset = -0.5
    m.subPixelInterpolationOffsetBits = 4
    m.maxInterpolationOffset = 0.5 - 1.0 / 16
    // A device that says what it keeps: its bits, and offsets from the first the bits make to the last.
    if l.subPixelInterpolationOffsetBits >= 4 && l.subPixelInterpolationOffsetBits <= 31 {
      m.subPixelInterpolationOffsetBits = l.subPixelInterpolationOffsetBits
      if l.minInterpolationOffset <= 0 && l.minInterpolationOffset >= -0.5 { m.minInterpolationOffset = l.minInterpolationOffset }
      let last = 0.5 - 1.0 / Float(1 << l.subPixelInterpolationOffsetBits)
      m.maxInterpolationOffset = l.maxInterpolationOffset > 0 ? min(l.maxInterpolationOffset, last) : last
    }
  }
  if f.shaderImageGatherExtended {
    m.minTexelGatherOffset = -8
    m.maxTexelGatherOffset = 7
  }
  if f.shaderClipDistance {
    m.maxClipDistances = 8
    m.maxCombinedClipAndCullDistances = 8
  }
  if f.shaderCullDistance {
    m.maxCullDistances = 8
    m.maxCombinedClipAndCullDistances = 8
  }
  if f.tessellation {
    m.maxTessellationGenerationLevel = 64
    m.maxTessellationControlPerVertexInputComponents = 64
    m.maxTessellationControlPerVertexOutputComponents = 64
    m.maxTessellationControlPerPatchOutputComponents = 120
    m.maxTessellationControlTotalOutputComponents = 2048
    m.maxTessellationEvaluationInputComponents = 64
    m.maxTessellationEvaluationOutputComponents = 64
  }
  if f.geometryShader {
    m.maxGeometryShaderInvocations = 32
    m.maxGeometryInputComponents = 64
    m.maxGeometryOutputComponents = 64
    m.maxGeometryOutputVertices = 256
    m.maxGeometryTotalOutputComponents = 1024
  }
}

/// The device's sparse properties as Vulkan words them.
func fillSparseProperties(_ p: inout VkPhysicalDeviceSparseProperties, _ l: DeviceLimits) {
  func b(_ v: Bool) -> VkBool32 { v ? 1 : 0 }
  let s = l.sparse
  p = VkPhysicalDeviceSparseProperties()
  guard l.features.sparseBinding else { return }
  p.residencyStandard2DBlockShape = b(s.residencyStandard2DBlockShape)
  p.residencyStandard2DMultisampleBlockShape = b(s.residencyStandard2DMultisampleBlockShape)
  p.residencyStandard3DBlockShape = b(s.residencyStandard3DBlockShape)
  p.residencyAlignedMipSize = b(s.residencyAlignedMipSize)
  p.residencyNonResidentStrict = b(s.residencyNonResidentStrict)
}

func fillSubgroupProperties(_ size: inout UInt32, _ stages: inout UInt32, _ ops: inout UInt32, _ l: DeviceLimits) {
  size = max(l.subgroupSize, 1)
  guard l.features.subgroupOperations else {
    stages = 0
    ops = 0
    return
  }
  stages = VK_SHADER_STAGE_COMPUTE_BIT.rawValue | VK_SHADER_STAGE_FRAGMENT_BIT.rawValue
  // Basic, vote, arithmetic, ballot, shuffle, shuffle relative, clustered and quad.
  ops = 0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x20 | 0x40 | 0x80
}

/// The structures of a `pNext` chain of properties that the device fills.
func fillPropertyStructures(_ chain: UnsafeMutableRawPointer?, _ gpu: any GPUDevice) {
  var next = unsafe chain
  while let q = unsafe next {
    let type = unsafe chainType(q)
    let following = unsafe chainNext(q)
    if unsafe fillPromotedProperties(q, type, gpu) {
    } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_3_PROPERTIES_EXT {
      // A dynamic topology stays in its class (points, lines or triangles): a vertex stage that writes a point size is the pipeline's.
      unsafe q.assumingMemoryBound(to: VkPhysicalDeviceExtendedDynamicState3PropertiesEXT.self).pointee
        .dynamicPrimitiveTopologyUnrestricted = 0
    } else if type == VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DESCRIPTOR_BUFFER_PROPERTIES_EXT {
      unsafe fillDescriptorBufferProperties(&q.assumingMemoryBound(to: VkPhysicalDeviceDescriptorBufferPropertiesEXT.self).pointee)
    }
    unsafe next = following
  }
}

// MARK: Formats and images

func formatProperties(_ format: VkFormat, _ l: DeviceLimits) -> VkFormatProperties {
  var f = VkFormatProperties()
  if let px = pixelFormat(format) {
    let bits = formatFeatureBits(px, l)
    f.optimalTilingFeatures = VkFormatFeatureFlags(bits)
    // Linear tiling is the core's placed images: the memory the application maps, and the image put in it.
    f.linearTilingFeatures = VkFormatFeatureFlags(formatFeatureBits(px, l, placed: true))
    f.bufferFeatures = VkFormatFeatureFlags(bufferFeatureBits(px, l))
  }
  // A vertex attribute's format needs no image name: the formats the pipelines fetch are the vertex buffer's.
  if vertexFormat(format) != nil { f.bufferFeatures |= VK_FORMAT_FEATURE_VERTEX_BUFFER_BIT.rawValue }
  return f
}

/// The Vulkan feature bits of a format as a texel buffer: the uniform, the storage and the atomic ones.
func bufferFeatureBits(_ format: PixelFormat, _ limits: DeviceLimits) -> UInt32 {
  let c = limits.formats(format)
  let f = limits.features
  var bits: UInt32 = 0
  if c.texelBuffer && f.uniformTexelBuffers { bits |= VK_FORMAT_FEATURE_UNIFORM_TEXEL_BUFFER_BIT.rawValue }
  if c.storageTexelBuffer && f.storageTexelBuffers {
    bits |= VK_FORMAT_FEATURE_STORAGE_TEXEL_BUFFER_BIT.rawValue
    if c.storageTexelBufferAtomic { bits |= VK_FORMAT_FEATURE_STORAGE_TEXEL_BUFFER_ATOMIC_BIT.rawValue }
  }
  return bits
}

/// What an image of the format, type, usage and flags may be on the device, or nil where none can be made.
func imageFormatProperties(_ format: VkFormat, _ type: VkImageType, _ usage: UInt32, _ flags: UInt32, _ l: DeviceLimits,
                           placed: Bool = false) -> VkImageFormatProperties?
{
  guard let px = pixelFormat(format) else { return nil }
  let f = l.features
  var listed = false
  if placed && !f.placedImages { return nil }
  for e in (placed ? l.placedFormatTable : l.formatTable) where e.format == px { listed = true }
  guard listed else { return nil }
  let c = placed ? l.placedFormats(px) : l.formats(px)
  // Flags: cube and mutable-format images only.
  let known = VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT.rawValue | VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT.rawValue
  if flags & ~known != 0 { return nil }
  if flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT.rawValue != 0 && !(f.cubeImages && type == VK_IMAGE_TYPE_2D) { return nil }
  if flags & VK_IMAGE_CREATE_MUTABLE_FORMAT_BIT.rawValue != 0 && !f.imageViews { return nil }
  var dimension3 = false
  var dimension1 = false
  if type == VK_IMAGE_TYPE_2D {
  } else if type == VK_IMAGE_TYPE_1D {
    // A 1D image is drawn into only where the device draws into rows (a colour attachment), and its formats are the colour ones.
    guard f.images1D, !px.isCompressed, !px.isDepthStencil,
      usage & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT.rawValue == 0,
      usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT.rawValue == 0 || f.attachments1D,
      flags & VK_IMAGE_CREATE_CUBE_COMPATIBLE_BIT.rawValue == 0
    else { return nil }
    dimension1 = true
  } else if type == VK_IMAGE_TYPE_3D {
    guard f.volumeImages else { return nil }
    dimension3 = true
  } else { return nil }
  // The usage the format allows, and the sample counts it allows all of them at.
  var samples: UInt32 = 0x7F
  var any = false
  if usage & VK_IMAGE_USAGE_SAMPLED_BIT.rawValue != 0 {
    guard c.sampled && f.sampledImages else { return nil }
    samples &= c.sampledSamples.rawValue
    any = true
  }
  if usage & VK_IMAGE_USAGE_STORAGE_BIT.rawValue != 0 {
    guard c.storage && f.storageImages else { return nil }
    samples &= c.storageSamples.rawValue
    any = true
  }
  if usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT.rawValue != 0 {
    guard c.renderTarget else { return nil }
    samples &= c.renderSamples.rawValue
    any = true
  }
  if usage & VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT.rawValue != 0 {
    guard c.depthTarget else { return nil }
    samples &= c.depthSamples.rawValue
    any = true
  }
  // An input attachment is read as a texture of the core, so the format must be one a pass can draw into and a shader can sample.
  if usage & VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT.rawValue != 0 {
    guard c.sampled && f.sampledImages, !px.isDepthStencil, !px.isCompressed else { return nil }
    samples &= c.sampledSamples.rawValue
    any = true
  }
  if !any { samples = 1 }
  if !f.multisample || dimension3 || placed { samples = 1 }
  if px.isCompressed { samples = 1 }
  samples &= sampleCountMask(l.maxSamples)
  if samples == 0 { samples = 1 }
  let dim = UInt32(max(l.maxImageDimension, 1))
  let dim3 = UInt32(max(l.maxImageDimension3D > 0 ? l.maxImageDimension3D : l.maxImageDimension, 1))
  let extent = dimension3 ? VkExtent3D(width: dim3, height: dim3, depth: dim3) : VkExtent3D(width: dim, height: dimension1 ? 1 : dim, depth: 1)
  var mips: UInt32 = 1
  if f.mipmaps { mips = UInt32(32 - max(dimension3 ? dim3 : dim, 1).leadingZeroBitCount) }
  let layers: UInt32 = dimension3 ? 1 : (f.arrayImages ? max(l.maxImageArrayLayers, 1) : (f.cubeImages ? 6 : 1))
  // The size an image may have is the most a combination of extent, levels and layers makes, and never under the 2 GiB Vulkan
  // requires of every format (the product of the limits is less for a row of two-byte texels).
  let minimumResourceSize: UInt64 = 1 << 31
  let texel = UInt64(max(px.texelBlock.bytes, 1))
  return VkImageFormatProperties(maxExtent: extent, maxMipLevels: mips, maxArrayLayers: layers, sampleCounts: samples,
                                 maxResourceSize: max(UInt64(extent.width) * UInt64(extent.height) * UInt64(extent.depth) * UInt64(layers) * texel, minimumResourceSize))
}
