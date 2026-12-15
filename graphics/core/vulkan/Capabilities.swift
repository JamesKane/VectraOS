// SPDX-License-Identifier: BSD-3-Clause

// What the physical device reports, and what the core says of it: the features the backend asks of the device (the
// ones the core has a flag for, taken where the device has them), the limits, and each format's capabilities from
// vkGetPhysicalDeviceFormatProperties. A flag is set from what the device reports and never assumed.

import GPUCore
import Vulkan

/// The features and properties of a physical device that the core names.
@safe struct HostFeatures {
  var core = VkPhysicalDeviceFeatures()
  var f11 = unsafe VkPhysicalDeviceVulkan11Features()
  var f12 = unsafe VkPhysicalDeviceVulkan12Features()
  var f13 = unsafe VkPhysicalDeviceVulkan13Features()
  var p11 = unsafe VkPhysicalDeviceVulkan11Properties()
  var p12 = unsafe VkPhysicalDeviceVulkan12Properties()
  var p13 = unsafe VkPhysicalDeviceVulkan13Properties()
  /// VK_EXT_custom_border_color's features, and whether the device has the extension (the structure is chained only then).
  var customBorder = unsafe VkPhysicalDeviceCustomBorderColorFeaturesEXT()
  var hasCustomBorder = false
  /// VK_EXT_extended_dynamic_state2's and _state3's features, and whether the device has each extension.
  var eds2 = unsafe VkPhysicalDeviceExtendedDynamicState2FeaturesEXT()
  var eds3 = unsafe VkPhysicalDeviceExtendedDynamicState3FeaturesEXT()
  var hasEds2 = false
  var hasEds3 = false
  var limits = VkPhysicalDeviceLimits()
  var sparse = VkPhysicalDeviceSparseProperties()
  /// The Vulkan version the device reports. A device of 1.3 or later has every feature the spec makes mandatory of it, which is how
  /// the flags for those are set: from what the device says it is, not assumed.
  var apiVersion: UInt32 = 0

  init() {
    unsafe f11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES
    unsafe f12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES
    unsafe f13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES
    unsafe p11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES
    unsafe p12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES
    unsafe p13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES
    unsafe customBorder.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CUSTOM_BORDER_COLOR_FEATURES_EXT
    unsafe eds2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_2_FEATURES_EXT
    unsafe eds3.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTENDED_DYNAMIC_STATE_3_FEATURES_EXT
  }

  /// What the device has.
  static func query(_ c: VulkanCommands, _ physical: VkPhysicalDevice) -> HostFeatures {
    var h = HostFeatures()
    h.hasCustomBorder = unsafe VulkanDevice.supports(c, physical, ["VK_EXT_custom_border_color"])
    h.hasEds2 = unsafe VulkanDevice.supports(c, physical, ["VK_EXT_extended_dynamic_state2"])
    h.hasEds3 = unsafe VulkanDevice.supports(c, physical, ["VK_EXT_extended_dynamic_state3"])
    var all = unsafe VkPhysicalDeviceFeatures2()
    unsafe all.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2
    unsafe withUnsafeMutablePointer(to: &h.customBorder) { pcb in
    unsafe withUnsafeMutablePointer(to: &h.eds2) { p2 in
    unsafe withUnsafeMutablePointer(to: &h.eds3) { p3 in
    unsafe h.f13.pNext = unsafe Self.chain(pcb, p2, p3, h.hasCustomBorder, h.hasEds2, h.hasEds3)
    unsafe withUnsafeMutablePointer(to: &h.f13) { p13 in
      unsafe h.f12.pNext = unsafe UnsafeMutableRawPointer(p13)
      unsafe withUnsafeMutablePointer(to: &h.f12) { p12 in
        unsafe h.f11.pNext = unsafe UnsafeMutableRawPointer(p12)
        unsafe withUnsafeMutablePointer(to: &h.f11) { p11 in
          unsafe all.pNext = unsafe UnsafeMutableRawPointer(p11)
          unsafe c.vkGetPhysicalDeviceFeatures2!(physical, &all)
        }
      }
    }
    }
    }
    }
    unsafe h.customBorder.pNext = nil
    unsafe h.eds2.pNext = nil
    unsafe h.eds3.pNext = nil
    unsafe h.f11.pNext = nil
    unsafe h.f12.pNext = nil
    unsafe h.f13.pNext = nil
    h.core = unsafe all.features
    var props = unsafe VkPhysicalDeviceProperties2()
    unsafe props.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2
    // The 1.1, 1.2 and 1.3 property structures, chained as the features' are (the backend's device is a 1.3 one).
    unsafe withUnsafeMutablePointer(to: &h.p13) { pp13 in
      unsafe h.p12.pNext = unsafe UnsafeMutableRawPointer(pp13)
      unsafe withUnsafeMutablePointer(to: &h.p12) { pp12 in
        unsafe h.p11.pNext = unsafe UnsafeMutableRawPointer(pp12)
        unsafe withUnsafeMutablePointer(to: &h.p11) { p in
          unsafe props.pNext = unsafe UnsafeMutableRawPointer(p)
          unsafe c.vkGetPhysicalDeviceProperties2!(physical, &props)
        }
      }
    }
    unsafe h.p11.pNext = nil
    unsafe h.p12.pNext = nil
    unsafe h.p13.pNext = nil
    h.limits = unsafe props.properties.limits
    h.sparse = unsafe props.properties.sparseProperties
    h.apiVersion = unsafe props.properties.apiVersion
    return h
  }

  /// The subgroup-size control the host offers: its features, its size range, and whether its compute stage may be given a size.
  var subgroupControl: HostSubgroupControl {
    HostSubgroupControl(
      featureSizeControl: unsafe f13.subgroupSizeControl != 0, featureFullSubgroups: unsafe f13.computeFullSubgroups != 0,
      operations: unsafe p11.subgroupSize > 0 && p11.subgroupSupportedOperations & VK_SUBGROUP_FEATURE_BASIC_BIT.rawValue != 0,
      size: unsafe p11.subgroupSize, min: unsafe p13.minSubgroupSize, max: unsafe p13.maxSubgroupSize,
      computeIsRequirable: unsafe p13.requiredSubgroupSizeStages & VK_SHADER_STAGE_COMPUTE_BIT.rawValue != 0)
  }

  /// The slots of the sampler heap this host allows (`SamplerHeapSizing`): its descriptor set and per-stage limits, with and
  /// without update-after-bind, and the samplers it lets exist.
  var samplerSlots: UInt32 {
    SamplerHeapSizing.slots(
      setUpdateAfterBind: unsafe p12.maxDescriptorSetUpdateAfterBindSamplers,
      stageUpdateAfterBind: unsafe p12.maxPerStageDescriptorUpdateAfterBindSamplers,
      set: limits.maxDescriptorSetSamplers, stage: limits.maxPerStageDescriptorSamplers,
      allocationCount: limits.maxSamplerAllocationCount)
  }

  /// What the backend asks of the device: the features the core names that the device has, the heap's, and what the
  /// backend's own commands need.
  func enabled(storageOK: Bool, texelOK: Bool = false, sparseQueue: Bool = false) -> HostFeatures {
    var e = HostFeatures()
    unsafe e.core.multiViewport = core.multiViewport
    // Sparse resources, where the queue the backend uses binds them.
    if sparseQueue && core.sparseBinding != 0 {
      unsafe e.core.sparseBinding = core.sparseBinding
      unsafe e.core.sparseResidencyBuffer = core.sparseResidencyBuffer
      unsafe e.core.sparseResidencyImage2D = core.sparseResidencyImage2D
      unsafe e.core.sparseResidencyImage3D = core.sparseResidencyImage3D
      unsafe e.core.sparseResidency2Samples = core.sparseResidency2Samples
      unsafe e.core.sparseResidency4Samples = core.sparseResidency4Samples
      unsafe e.core.sparseResidency8Samples = core.sparseResidency8Samples
      unsafe e.core.sparseResidency16Samples = core.sparseResidency16Samples
      unsafe e.core.sparseResidencyAliased = core.sparseResidencyAliased
    }
    e.hasCustomBorder = hasCustomBorder
    unsafe e.customBorder.customBorderColors = customBorder.customBorderColors
    unsafe e.customBorder.customBorderColorWithoutFormat = customBorder.customBorderColorWithoutFormat
    e.hasEds2 = hasEds2
    e.hasEds3 = hasEds3
    unsafe e.eds2.extendedDynamicState2LogicOp = unsafe eds2.extendedDynamicState2LogicOp
    unsafe e.eds2.extendedDynamicState2 = unsafe eds2.extendedDynamicState2
    unsafe e.eds3.extendedDynamicState3PolygonMode = unsafe eds3.extendedDynamicState3PolygonMode
    unsafe e.eds3.extendedDynamicState3DepthClampEnable = unsafe eds3.extendedDynamicState3DepthClampEnable
    unsafe e.eds3.extendedDynamicState3SampleMask = unsafe eds3.extendedDynamicState3SampleMask
    unsafe e.eds3.extendedDynamicState3AlphaToCoverageEnable = unsafe eds3.extendedDynamicState3AlphaToCoverageEnable
    unsafe e.eds3.extendedDynamicState3LogicOpEnable = unsafe eds3.extendedDynamicState3LogicOpEnable
    unsafe e.eds3.extendedDynamicState3ColorBlendEnable = unsafe eds3.extendedDynamicState3ColorBlendEnable
    unsafe e.eds3.extendedDynamicState3ColorBlendEquation = unsafe eds3.extendedDynamicState3ColorBlendEquation
    unsafe e.eds3.extendedDynamicState3ColorWriteMask = unsafe eds3.extendedDynamicState3ColorWriteMask
    unsafe e.core.samplerAnisotropy = core.samplerAnisotropy
    unsafe e.core.depthClamp = core.depthClamp
    unsafe e.core.depthBiasClamp = core.depthBiasClamp
    unsafe e.core.fillModeNonSolid = core.fillModeNonSolid
    unsafe e.core.wideLines = core.wideLines
    unsafe e.core.depthBounds = core.depthBounds
    unsafe e.core.independentBlend = core.independentBlend
    unsafe e.core.dualSrcBlend = core.dualSrcBlend
    unsafe e.core.logicOp = core.logicOp
    unsafe e.core.geometryShader = core.geometryShader
    unsafe e.core.tessellationShader = core.tessellationShader
    unsafe e.core.sampleRateShading = core.sampleRateShading
    unsafe e.core.textureCompressionASTC_LDR = core.textureCompressionASTC_LDR
    unsafe e.core.textureCompressionETC2 = core.textureCompressionETC2
    unsafe e.core.textureCompressionBC = core.textureCompressionBC
    unsafe e.core.multiDrawIndirect = core.multiDrawIndirect
    unsafe e.core.drawIndirectFirstInstance = core.drawIndirectFirstInstance
    unsafe e.core.imageCubeArray = core.imageCubeArray
    unsafe e.core.pipelineStatisticsQuery = core.pipelineStatisticsQuery
    unsafe e.core.shaderFloat64 = core.shaderFloat64
    unsafe e.core.shaderInt64 = core.shaderInt64
    unsafe e.core.shaderInt16 = core.shaderInt16
    unsafe e.core.shaderStorageImageExtendedFormats = core.shaderStorageImageExtendedFormats
    unsafe e.core.shaderStorageImageReadWithoutFormat = core.shaderStorageImageReadWithoutFormat
    unsafe e.core.shaderStorageImageWriteWithoutFormat = core.shaderStorageImageWriteWithoutFormat
    unsafe e.core.shaderStorageImageMultisample = core.shaderStorageImageMultisample
    unsafe e.core.shaderClipDistance = core.shaderClipDistance
    unsafe e.core.shaderCullDistance = core.shaderCullDistance
    unsafe e.core.shaderImageGatherExtended = core.shaderImageGatherExtended
    unsafe e.core.shaderResourceMinLod = core.shaderResourceMinLod
    unsafe e.f11.multiview = f11.multiview
    unsafe e.f11.shaderDrawParameters = f11.shaderDrawParameters
    unsafe e.f12.bufferDeviceAddress = 1
    unsafe e.f12.timelineSemaphore = 1
    // The bindless heap (descriptor indexing).
    unsafe e.f12.descriptorIndexing = 1
    unsafe e.f12.runtimeDescriptorArray = 1
    unsafe e.f12.descriptorBindingPartiallyBound = 1
    unsafe e.f12.descriptorBindingSampledImageUpdateAfterBind = 1
    unsafe e.f12.shaderSampledImageArrayNonUniformIndexing = 1
    if storageOK {
      unsafe e.f12.descriptorBindingStorageImageUpdateAfterBind = 1
      unsafe e.f12.shaderStorageImageArrayNonUniformIndexing = 1
    }
    if texelOK {
      unsafe e.f12.descriptorBindingUniformTexelBufferUpdateAfterBind = 1
      unsafe e.f12.descriptorBindingStorageTexelBufferUpdateAfterBind = 1
      unsafe e.f12.shaderUniformTexelBufferArrayNonUniformIndexing = 1
      unsafe e.f12.shaderStorageTexelBufferArrayNonUniformIndexing = 1
    }
    unsafe e.f12.shaderFloat16 = f12.shaderFloat16
    unsafe e.f12.shaderInt8 = f12.shaderInt8
    unsafe e.f12.drawIndirectCount = f12.drawIndirectCount
    unsafe e.f12.samplerMirrorClampToEdge = f12.samplerMirrorClampToEdge
    unsafe e.f12.shaderBufferInt64Atomics = f12.shaderBufferInt64Atomics
    unsafe e.f12.shaderOutputViewportIndex = f12.shaderOutputViewportIndex
    unsafe e.f12.shaderOutputLayer = f12.shaderOutputLayer
    // Subgroup size control, where the host's compute stage can be given a size (see `subgroupControl`).
    let control = subgroupControl
    unsafe e.f13.subgroupSizeControl = control.sizeControl ? 1 : 0
    unsafe e.f13.computeFullSubgroups = control.fullSubgroups ? 1 : 0
    unsafe e.f13.dynamicRendering = 1
    unsafe e.f13.synchronization2 = 1
    unsafe e.f13.shaderDemoteToHelperInvocation = f13.shaderDemoteToHelperInvocation
    unsafe e.f13.shaderTerminateInvocation = f13.shaderTerminateInvocation
    unsafe e.f13.shaderIntegerDotProduct = f13.shaderIntegerDotProduct
    unsafe e.f13.shaderZeroInitializeWorkgroupMemory = f13.shaderZeroInitializeWorkgroupMemory
    unsafe e.f12.vulkanMemoryModel = f12.vulkanMemoryModel
    unsafe e.f12.vulkanMemoryModelDeviceScope = f12.vulkanMemoryModelDeviceScope
    return e
  }

  /// Calls `body` with the head of the feature chain (a `VkPhysicalDeviceFeatures2`, for `VkDeviceCreateInfo.pNext`).
  mutating func withChain<R>(_ body: (UnsafeRawPointer) -> R) -> R {
    var all = unsafe VkPhysicalDeviceFeatures2()
    unsafe all.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2
    unsafe all.features = core
    let (haveBorder, have2, have3) = (hasCustomBorder, hasEds2, hasEds3)
    return unsafe withUnsafeMutablePointer(to: &customBorder) { pcb in
      return unsafe withUnsafeMutablePointer(to: &eds2) { p2 in
      return unsafe withUnsafeMutablePointer(to: &eds3) { p3 in
      unsafe f13.pNext = unsafe Self.chain(pcb, p2, p3, haveBorder, have2, have3)
      return unsafe withUnsafeMutablePointer(to: &f13) { p13 in
        unsafe f12.pNext = unsafe UnsafeMutableRawPointer(p13)
        return unsafe withUnsafeMutablePointer(to: &f12) { p12 in
          unsafe f11.pNext = unsafe UnsafeMutableRawPointer(p12)
          return unsafe withUnsafeMutablePointer(to: &f11) { p11 in
            unsafe all.pNext = unsafe UnsafeMutableRawPointer(p11)
            return withUnsafePointer(to: &all) { unsafe body(UnsafeRawPointer($0)) }
          }
        }
      }
      }
      }
    }
  }

  /// The features chained from the 1.3 structure: custom border colours and the dynamic states', each only where the device has its
  /// extension.
  static func chain(_ border: UnsafeMutablePointer<VkPhysicalDeviceCustomBorderColorFeaturesEXT>,
                    _ eds2: UnsafeMutablePointer<VkPhysicalDeviceExtendedDynamicState2FeaturesEXT>,
                    _ eds3: UnsafeMutablePointer<VkPhysicalDeviceExtendedDynamicState3FeaturesEXT>,
                    _ hasBorder: Bool, _ has2: Bool, _ has3: Bool) -> UnsafeMutableRawPointer? {
    nonisolated(unsafe) var next: UnsafeMutableRawPointer?
    if has3 {
      unsafe eds3.pointee.pNext = unsafe next
      unsafe next = unsafe UnsafeMutableRawPointer(eds3)
    }
    if has2 {
      unsafe eds2.pointee.pNext = unsafe next
      unsafe next = unsafe UnsafeMutableRawPointer(eds2)
    }
    if hasBorder {
      unsafe border.pointee.pNext = unsafe next
      unsafe next = unsafe UnsafeMutableRawPointer(border)
    }
    return unsafe next
  }

  /// The core's limits and features as this device offers them.
  func deviceLimits(_ c: VulkanCommands, _ physical: VkPhysicalDevice, storageOK: Bool, texelOK: Bool, timestampBits: UInt32,
                    queueFlags: UInt32) -> DeviceLimits {
    var l = DeviceLimits()
    var f = DeviceFeatures()
    // What Vulkan 1.3 requires of every device (the backend's device needs dynamic rendering, which is 1.3's).
    let required = apiVersion >= (1 << 22) | (3 << 12)
    // The queue the backend uses does graphics, which includes transfers.
    let transfer = queueFlags & (VK_QUEUE_GRAPHICS_BIT.rawValue | VK_QUEUE_COMPUTE_BIT.rawValue | VK_QUEUE_TRANSFER_BIT.rawValue) != 0
    f.indexedDraw = required
    f.indirectDraw = required
    f.indirectDispatch = required
    f.sampledImages = required
    f.uniformTexelBuffers = texelOK
    f.storageTexelBuffers = texelOK
    f.storageImages = storageOK
    f.timestampQueries = timestampBits > 0
    f.occlusionQueries = required
    f.loadAttachments = required
    f.multipleDrawsPerPass = required
    f.multipleColorAttachments = limits.maxColorAttachments > 1
    // Images: depth and stencil are set below, from the formats the device offers.
    f.mipmaps = required
    f.arrayImages = limits.maxImageArrayLayers > 1
    f.cubeImages = required
    f.volumeImages = limits.maxImageDimension3D > 1
    f.multisample = limits.framebufferColorSampleCounts > 1
    f.imageViews = required
    f.images1D = required
    f.imageSwizzle = required
    f.compressedASTC = core.textureCompressionASTC_LDR != 0
    f.compressedETC2 = core.textureCompressionETC2 != 0
    f.compressedBC = core.textureCompressionBC != 0
    // Samplers.
    f.samplerAnisotropy = core.samplerAnisotropy != 0
    f.samplerCompare = required
    f.samplerBorder = required
    f.customBorderColor = unsafe hasCustomBorder && customBorder.customBorderColors != 0 && customBorder.customBorderColorWithoutFormat != 0
    f.unnormalizedCoordinates = required
    f.samplerMinMagFilters = required
    f.samplerAxisAddressModes = required
    f.samplerMirrorClampToEdge = unsafe f12.samplerMirrorClampToEdge != 0
    // Pipeline state.
    f.cullModes = required
    f.rasterizerDiscard = required
    f.generalBlend = required
    f.independentBlend = core.independentBlend != 0
    f.dualSourceBlend = core.dualSrcBlend != 0
    f.logicOps = core.logicOp != 0
    f.fillModeNonSolid = core.fillModeNonSolid != 0
    f.wideLines = core.wideLines != 0
    f.depthClamp = core.depthClamp != 0
    f.depthBias = required
    f.depthBounds = core.depthBounds != 0
    f.geometryShader = core.geometryShader != 0
    f.tessellation = core.tessellationShader != 0
    f.multiview = unsafe f11.multiview != 0
    f.extendedTopologies = required
    f.primitiveRestart = required
    f.sampleShading = core.sampleRateShading != 0
    f.alphaToCoverage = required
    // alphaToOne and depthStencilResolve are reported false: the backend doesn't enable or replay them.
    f.alphaToOne = false
    f.specializationConstants = required
    f.dynamicState = required
    // Vulkan 1.3 has the states of VK_EXT_extended_dynamic_state and _state2 (but the logic operation) in its core; the others have
    // features of their own (`HostFeatures.eds2`, `eds3`).
    if required { f.dynamicStates = .state1 | .state2 }
    // Each of these has a feature of its own, on the extension, and a command the host must have given out (a Venus driver of a protocol
    // without it gives none): nothing is taken from a device that lacks either.
    if unsafe hasEds2 && eds2.extendedDynamicState2LogicOp != 0 && core.logicOp != 0 && (unsafe c.vkCmdSetLogicOpEXT != nil) { f.dynamicStates = f.dynamicStates | .logicOp }
    if unsafe hasEds3 {
      if unsafe eds3.extendedDynamicState3PolygonMode != 0, unsafe c.vkCmdSetPolygonModeEXT != nil { f.dynamicStates = f.dynamicStates | .polygonMode }
      if unsafe eds3.extendedDynamicState3DepthClampEnable != 0, unsafe c.vkCmdSetDepthClampEnableEXT != nil { f.dynamicStates = f.dynamicStates | .depthClamp }
      if unsafe eds3.extendedDynamicState3SampleMask != 0, unsafe c.vkCmdSetSampleMaskEXT != nil { f.dynamicStates = f.dynamicStates | .sampleMask }
      if unsafe eds3.extendedDynamicState3AlphaToCoverageEnable != 0, unsafe c.vkCmdSetAlphaToCoverageEnableEXT != nil { f.dynamicStates = f.dynamicStates | .alphaToCoverage }
      if unsafe eds3.extendedDynamicState3LogicOpEnable != 0, unsafe c.vkCmdSetLogicOpEnableEXT != nil { f.dynamicStates = f.dynamicStates | .logicOpEnable }
      if unsafe eds3.extendedDynamicState3ColorBlendEnable != 0, unsafe c.vkCmdSetColorBlendEnableEXT != nil { f.dynamicStates = f.dynamicStates | .blendEnable }
      if unsafe eds3.extendedDynamicState3ColorBlendEquation != 0, unsafe c.vkCmdSetColorBlendEquationEXT != nil { f.dynamicStates = f.dynamicStates | .blendEquation }
      if unsafe eds3.extendedDynamicState3ColorWriteMask != 0, unsafe c.vkCmdSetColorWriteMaskEXT != nil { f.dynamicStates = f.dynamicStates | .writeMask }
    }
    // Commands.
    f.copyImage = required && transfer
    f.blitImage = required && transfer
    f.resolveImage = required && transfer && f.multisample
    f.resolveAttachments = required && f.multisample
    f.depthStencilResolve = false
    f.imageRegionCopies = required && transfer
    f.fillBuffer = required && transfer
    f.updateBuffer = required && transfer
    f.clearImage = required && transfer
    f.clearAttachments = required
    f.drawIndirectCount = unsafe f12.drawIndirectCount != 0
    f.pipelineStatisticsQueries = core.pipelineStatisticsQuery != 0
    f.importHandle = false
    // What shaders may do.
    f.shaderFloat16 = unsafe f12.shaderFloat16 != 0
    f.shaderInt8 = unsafe f12.shaderInt8 != 0
    f.shaderInt16 = core.shaderInt16 != 0
    f.shaderInt64 = core.shaderInt64 != 0
    f.shaderFloat64 = core.shaderFloat64 != 0
    f.subgroupOperations = unsafe p11.subgroupSize > 0 && p11.subgroupSupportedOperations & VK_SUBGROUP_FEATURE_BASIC_BIT.rawValue != 0
    f.shaderAtomic32 = required
    f.shaderAtomic64 = unsafe f12.shaderBufferInt64Atomics != 0
    f.shaderDerivatives = required
    f.shaderStorageImageExtendedFormats = core.shaderStorageImageExtendedFormats != 0
    f.shaderStorageImageReadWithoutFormat = core.shaderStorageImageReadWithoutFormat != 0
    f.shaderStorageImageWriteWithoutFormat = core.shaderStorageImageWriteWithoutFormat != 0
    f.shaderClipDistance = core.shaderClipDistance != 0
    f.shaderCullDistance = core.shaderCullDistance != 0
    f.shaderImageGatherExtended = core.shaderImageGatherExtended != 0
    f.shaderMinLod = core.shaderResourceMinLod != 0
    f.shaderDrawParameters = unsafe f11.shaderDrawParameters != 0
    f.shaderDemoteToHelperInvocation = unsafe f13.shaderDemoteToHelperInvocation != 0
    f.shaderTerminateInvocation = unsafe f13.shaderTerminateInvocation != 0
    f.shaderIntegerDotProduct = unsafe f13.shaderIntegerDotProduct != 0
    f.shaderZeroInitializeWorkgroupMemory = unsafe f13.shaderZeroInitializeWorkgroupMemory != 0
    f.vulkanMemoryModel = unsafe f12.vulkanMemoryModel != 0
    f.vulkanMemoryModelDeviceScope = unsafe f12.vulkanMemoryModelDeviceScope != 0
    // A compute pipeline's required size and full-subgroups flag go to the host's pipeline (`makeComputePipeline(subgroups:)`),
    // so the control is reported where the host has it for its compute stage and subgroup operations.
    let control = subgroupControl
    f.subgroupSizeControl = f.subgroupOperations && control.sizeControl
    f.computeFullSubgroups = f.subgroupSizeControl && control.fullSubgroups
    f.shaderViewportIndexLayer = unsafe f12.shaderOutputLayer != 0
    f.multiViewport = core.multiViewport != 0
    f.shaderOutputViewportIndex = unsafe f12.shaderOutputViewportIndex != 0 && f.multiViewport
    // Sparse resources: the device's, where the queue the backend uses binds them (the features enabled are the same).
    let sparseQueue = queueFlags & VK_QUEUE_SPARSE_BINDING_BIT.rawValue != 0 && core.sparseBinding != 0
    f.sparseBinding = sparseQueue
    f.sparseResidencyBuffer = sparseQueue && core.sparseResidencyBuffer != 0
    f.sparseResidencyImage2D = sparseQueue && core.sparseResidencyImage2D != 0
    f.sparseResidencyImage3D = sparseQueue && core.sparseResidencyImage3D != 0
    f.sparseResidency2Samples = sparseQueue && core.sparseResidency2Samples != 0
    f.sparseResidency4Samples = sparseQueue && core.sparseResidency4Samples != 0
    f.sparseResidency8Samples = sparseQueue && core.sparseResidency8Samples != 0
    f.sparseResidency16Samples = sparseQueue && core.sparseResidency16Samples != 0
    f.sparseResidencyAliased = sparseQueue && core.sparseResidencyAliased != 0
    // OpImageSparse* reach the host as the application wrote them only without the lowering; the core says none.
    f.shaderResourceResidency = false
    f.shaderSampleRateShading = core.sampleRateShading != 0

    // Limits.
    l.heapTextures = Heap.textureCapacity
    l.heapSamplers = samplerSlots
    if f.subgroupSizeControl {
      l.minSubgroupSize = control.minSize
      l.maxSubgroupSize = control.maxSize
    }
    l.heapStorageImages = storageOK ? VulkanDevice.heapStorageImageSlots : 0
    l.heapTexelBuffers = texelOK ? VulkanDevice.heapTexelBufferSlots : 0
    l.heapStorageTexelBuffers = texelOK ? VulkanDevice.heapTexelBufferSlots : 0
    l.maxTexelBufferElements = texelOK ? limits.maxTexelBufferElements : 0
    l.maxImageDimension = Int32(truncatingIfNeeded: limits.maxImageDimension2D)
    l.maxImageDimension3D = Int32(truncatingIfNeeded: limits.maxImageDimension3D)
    l.maxImageArrayLayers = limits.maxImageArrayLayers
    let sampleSets = limits.framebufferColorSampleCounts & limits.framebufferDepthSampleCounts
    l.maxSamples = SampleCounts(rawValue: sampleSets).maximum
    if l.maxSamples == 0 { l.maxSamples = 1 }
    l.maxAnisotropy = core.samplerAnisotropy != 0 ? limits.maxSamplerAnisotropy : 1
    l.maxLineWidth = core.wideLines != 0 ? limits.lineWidthRange.1 : 1
    l.maxColorAttachments = min(limits.maxColorAttachments, 8)
    l.maxMultiviewViews = unsafe f11.multiview != 0 ? p11.maxMultiviewViewCount : 0
    l.maxPatchControlPoints = core.tessellationShader != 0 ? limits.maxTessellationPatchSize : 0
    l.subgroupSize = unsafe f.subgroupOperations ? p11.subgroupSize : 0
    l.maxViewports = f.multiViewport ? max(limits.maxViewports, 1) : 1
    l.maxViewportWidth = limits.maxViewportDimensions.0
    l.maxViewportHeight = limits.maxViewportDimensions.1
    l.viewportBoundsMin = limits.viewportBoundsRange.0
    l.viewportBoundsMax = limits.viewportBoundsRange.1
    l.viewportSubPixelBits = limits.viewportSubPixelBits
    if f.sampleShading {
      l.minInterpolationOffset = limits.minInterpolationOffset
      l.maxInterpolationOffset = limits.maxInterpolationOffset
      l.subPixelInterpolationOffsetBits = limits.subPixelInterpolationOffsetBits
    }
    if f.sparseBinding {
      l.sparseAddressSpaceSize = limits.sparseAddressSpaceSize
      l.sparse.residencyStandard2DBlockShape = sparse.residencyStandard2DBlockShape != 0
      l.sparse.residencyStandard2DMultisampleBlockShape = sparse.residencyStandard2DMultisampleBlockShape != 0
      l.sparse.residencyStandard3DBlockShape = sparse.residencyStandard3DBlockShape != 0
      l.sparse.residencyAlignedMipSize = sparse.residencyAlignedMipSize != 0
      l.sparse.residencyNonResidentStrict = sparse.residencyNonResidentStrict != 0
    }
    // The period is in nanoseconds a tick (a float); kept in picoseconds.
    l.timestampPeriodPicoseconds = timestampBits > 0 ? UInt64(limits.timestampPeriod * 1000) : 0

    // Each format's capabilities, from what the device says it can do with it.
    func capabilities(_ format: PixelFormat, _ t: UInt32, _ b: UInt32, texel: Bool) -> FormatCapabilities? {
      func has(_ bit: VkFormatFeatureFlagBits) -> Bool { t & bit.rawValue != 0 }
      var caps = FormatCapabilities()
      caps.sampled = has(VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT)
      caps.filterable = has(VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT)
      caps.renderTarget = has(VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT)
      caps.blendable = has(VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT)
      caps.storage = storageOK && has(VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT)
      caps.storageAtomic = caps.storage && has(VK_FORMAT_FEATURE_STORAGE_IMAGE_ATOMIC_BIT)
      caps.depthTarget = has(VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT)
      caps.blitSource = has(VK_FORMAT_FEATURE_BLIT_SRC_BIT)
      caps.blitDestination = has(VK_FORMAT_FEATURE_BLIT_DST_BIT)
      caps.texelBuffer = texel && b & VK_FORMAT_FEATURE_UNIFORM_TEXEL_BUFFER_BIT.rawValue != 0
      caps.storageTexelBuffer = texel && b & VK_FORMAT_FEATURE_STORAGE_TEXEL_BUFFER_BIT.rawValue != 0
      caps.storageTexelBufferAtomic = caps.storageTexelBuffer && b & VK_FORMAT_FEATURE_STORAGE_TEXEL_BUFFER_ATOMIC_BIT.rawValue != 0
      if !(caps.sampled || caps.renderTarget || caps.storage || caps.depthTarget || caps.blitSource || caps.blitDestination
        || caps.texelBuffer || caps.storageTexelBuffer) { return nil }
      let sampledSamples: UInt32
      if format.isDepthStencil {
        sampledSamples = limits.sampledImageDepthSampleCounts
      } else if format.channelClass == .float {
        sampledSamples = limits.sampledImageColorSampleCounts
      } else {
        sampledSamples = limits.sampledImageIntegerSampleCounts
      }
      caps.sampledSamples = SampleCounts(rawValue: sampledSamples | 1)
      caps.renderSamples = SampleCounts(rawValue: (format.channelClass == .float ? limits.framebufferColorSampleCounts
                                                   : limits.framebufferColorSampleCounts & limits.sampledImageIntegerSampleCounts) | 1)
      caps.depthSamples = SampleCounts(rawValue: limits.framebufferDepthSampleCounts | limits.framebufferStencilSampleCounts | 1)
      caps.storageSamples = SampleCounts(rawValue: limits.storageImageSampleCounts | 1)
      return caps
    }
    for format in PixelFormat.all {
      var props = VkFormatProperties()
      unsafe c.vkGetPhysicalDeviceFormatProperties!(physical, format.vk, &props)
      if let caps = capabilities(format, props.optimalTilingFeatures, props.bufferFeatures, texel: texelOK) { l.setFormat(format, caps) }
      // Placed images are linear: what the host says of linear tiling, of the images alone (their memory is the application's).
      if var caps = capabilities(format, props.linearTilingFeatures, 0, texel: false) {
        caps.sampledSamples = .one
        caps.renderSamples = .one
        caps.storageSamples = .one
        caps.depthSamples = .one
        l.setPlacedFormat(format, caps)
        f.placedImages = true
      }
    }
    f.shaderImageAtomics = l.formats(.r32uint).storageAtomic
    for format in PixelFormat.all where l.formats(format).depthTarget {
      if format.hasDepth { f.depth = true }
      if format.hasStencil { f.stencil = true }
    }
    l.features = f
    return l
  }
}
