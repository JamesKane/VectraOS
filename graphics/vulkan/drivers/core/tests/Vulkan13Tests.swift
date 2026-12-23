// SPDX-License-Identifier: BSD-3-Clause

// What Vulkan 1.3 asks of a device that the layer takes up in its own right: the mandatory features and the limits the
// Khronos CTS's tables check (info.device_mandatory_features, info.device_properties, the limits validation), imageless
// framebuffers, pipeline creation cache control, inline uniform blocks, and sixteen vertex bindings. Driven through the layer's
// vkGetInstanceProcAddr over the fake core device (Harness.swift).

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import GPUCore
import GPUCoreMali
import Testing
import TDVulkan
@testable import VulkanCoreDriver
import VulkanLowering

/// A device as the Mali backend describes itself in its features (the ones that bear on Vulkan's tables): no geometry, tessellation or
/// clip distances; multisampling and sample shading; subgroups of 16; every compiler capability of Vulkan 1.3.
func maliLikeLimits() -> DeviceLimits {
  var l = FakeGPU.fullLimits()
  l.features.geometryShader = false
  l.features.tessellation = false
  l.features.shaderClipDistance = false
  l.features.shaderCullDistance = false
  l.features.shaderImageGatherExtended = false
  l.features.shaderFloat64 = false
  l.features.multiViewport = false
  l.maxViewports = 1
  l.maxTexelBufferElements = 1 << 27
  l.heapSamplers = 4096
  l.heapTextures = 4096
  l.heapStorageImages = 1024
  l.maxImageDimension = 4096
  l.maxImageDimension3D = 512
  l.maxSamples = 16
  l.subgroupSize = 16
  l.features.subgroupOperations = true
  l.features.shaderDemoteToHelperInvocation = true
  l.features.shaderTerminateInvocation = true
  l.features.shaderIntegerDotProduct = true
  l.features.shaderZeroInitializeWorkgroupMemory = true
  l.features.vulkanMemoryModel = true
  l.features.vulkanMemoryModelDeviceScope = true
  l.features.subgroupSizeControl = true
  l.features.computeFullSubgroups = true
  return l
}

/// The rows of the CTS's `FeatureLimitTable` (vktApiFeatureInfo.cpp, validateLimits), checked against what the layer reports: a limit
/// below its minimum or above its maximum, and the limits a feature that is off must leave at what the table gives for it.
func ctsLimitFailures(_ vk: VK) -> [String] {
  var p = VkPhysicalDeviceProperties()
  vk.fn("vkGetPhysicalDeviceProperties", PFN_vkGetPhysicalDeviceProperties.self)(vk.physical, &p)
  var f = VkPhysicalDeviceFeatures()
  vk.fn("vkGetPhysicalDeviceFeatures", PFN_vkGetPhysicalDeviceFeatures.self)(vk.physical, &f)
  let l = p.limits
  var failures: [String] = []
  func min(_ name: String, _ v: Double, _ least: Double, unless on: Bool = true, off: Double = 0) {
    let need = on ? least : off
    if v < need { failures.append("\(name) \(v) < \(need)") }
  }
  func max(_ name: String, _ v: Double, _ most: Double, unless on: Bool = true, off: Double = 0) {
    let need = on ? most : off
    if v > need { failures.append("\(name) \(v) > \(need)") }
  }
  func pot(_ name: String, _ v: UInt64) { if v == 0 || v & (v - 1) != 0 { failures.append("\(name) \(v) is not a power of two") } }
  func bits(_ name: String, _ v: UInt32, _ least: UInt32, unless on: Bool = true, off: UInt32 = 0) {
    let need = on ? least : off
    if v & need != need { failures.append("\(name) \(v) lacks \(need)") }
  }
  let stages = 3.0 + (f.tessellationShader != 0 ? 2 : 0) + (f.geometryShader != 0 ? 1 : 0)
  min("maxImageDimension1D", Double(l.maxImageDimension1D), 4096)
  min("maxImageDimension2D", Double(l.maxImageDimension2D), 4096)
  min("maxImageDimension3D", Double(l.maxImageDimension3D), 256)
  min("maxImageDimensionCube", Double(l.maxImageDimensionCube), 4096)
  min("maxImageArrayLayers", Double(l.maxImageArrayLayers), 256)
  min("maxTexelBufferElements", Double(l.maxTexelBufferElements), 65536)
  min("maxUniformBufferRange", Double(l.maxUniformBufferRange), 16384)
  min("maxStorageBufferRange", Double(l.maxStorageBufferRange), 134_217_728)
  min("maxPushConstantsSize", Double(l.maxPushConstantsSize), 128)
  min("maxMemoryAllocationCount", Double(l.maxMemoryAllocationCount), 4096)
  min("maxSamplerAllocationCount", Double(l.maxSamplerAllocationCount), 4000)
  min("bufferImageGranularity", Double(l.bufferImageGranularity), 1)
  max("bufferImageGranularity", Double(l.bufferImageGranularity), 131_072)
  min("sparseAddressSpaceSize", Double(l.sparseAddressSpaceSize), 2.0 * 1073741824, unless: f.sparseBinding != 0)
  min("maxBoundDescriptorSets", Double(l.maxBoundDescriptorSets), 4)
  min("maxPerStageDescriptorSamplers", Double(l.maxPerStageDescriptorSamplers), 16)
  min("maxPerStageDescriptorUniformBuffers", Double(l.maxPerStageDescriptorUniformBuffers), 12)
  min("maxPerStageDescriptorStorageBuffers", Double(l.maxPerStageDescriptorStorageBuffers), 4)
  min("maxPerStageDescriptorSampledImages", Double(l.maxPerStageDescriptorSampledImages), 16)
  min("maxPerStageDescriptorStorageImages", Double(l.maxPerStageDescriptorStorageImages), 4)
  min("maxPerStageDescriptorInputAttachments", Double(l.maxPerStageDescriptorInputAttachments), 4)
  min("maxDescriptorSetSamplers", Double(l.maxDescriptorSetSamplers), stages * 16)
  min("maxDescriptorSetUniformBuffers", Double(l.maxDescriptorSetUniformBuffers), stages * 12)
  min("maxDescriptorSetUniformBuffersDynamic", Double(l.maxDescriptorSetUniformBuffersDynamic), 8)
  min("maxDescriptorSetStorageBuffers", Double(l.maxDescriptorSetStorageBuffers), stages * 4)
  min("maxDescriptorSetStorageBuffersDynamic", Double(l.maxDescriptorSetStorageBuffersDynamic), 4)
  min("maxDescriptorSetSampledImages", Double(l.maxDescriptorSetSampledImages), stages * 16)
  min("maxDescriptorSetStorageImages", Double(l.maxDescriptorSetStorageImages), stages * 4)
  min("maxDescriptorSetInputAttachments", Double(l.maxDescriptorSetInputAttachments), 4)
  min("maxVertexInputAttributes", Double(l.maxVertexInputAttributes), 16)
  min("maxVertexInputBindings", Double(l.maxVertexInputBindings), 16)
  min("maxVertexInputAttributeOffset", Double(l.maxVertexInputAttributeOffset), 2047)
  min("maxVertexInputBindingStride", Double(l.maxVertexInputBindingStride), 2048)
  // Up to three vertices past a draw's last are read: no more than the Mali backend maps after a memory.
  #expect(Int(l.maxVertexInputBindingStride) <= MaliDevice.vertexBytes)
  min("maxVertexOutputComponents", Double(l.maxVertexOutputComponents), 64)
  let tess = f.tessellationShader != 0
  min("maxTessellationGenerationLevel", Double(l.maxTessellationGenerationLevel), 64, unless: tess)
  min("maxTessellationPatchSize", Double(l.maxTessellationPatchSize), 32, unless: tess)
  min("maxTessellationControlPerVertexInputComponents", Double(l.maxTessellationControlPerVertexInputComponents), 64, unless: tess)
  min("maxTessellationControlPerVertexOutputComponents", Double(l.maxTessellationControlPerVertexOutputComponents), 64, unless: tess)
  min("maxTessellationControlPerPatchOutputComponents", Double(l.maxTessellationControlPerPatchOutputComponents), 120, unless: tess)
  min("maxTessellationControlTotalOutputComponents", Double(l.maxTessellationControlTotalOutputComponents), 2048, unless: tess)
  min("maxTessellationEvaluationInputComponents", Double(l.maxTessellationEvaluationInputComponents), 64, unless: tess)
  min("maxTessellationEvaluationOutputComponents", Double(l.maxTessellationEvaluationOutputComponents), 64, unless: tess)
  let geometry = f.geometryShader != 0
  min("maxGeometryShaderInvocations", Double(l.maxGeometryShaderInvocations), 32, unless: geometry)
  min("maxGeometryInputComponents", Double(l.maxGeometryInputComponents), 64, unless: geometry)
  min("maxGeometryOutputComponents", Double(l.maxGeometryOutputComponents), 64, unless: geometry)
  min("maxGeometryOutputVertices", Double(l.maxGeometryOutputVertices), 256, unless: geometry)
  min("maxGeometryTotalOutputComponents", Double(l.maxGeometryTotalOutputComponents), 1024, unless: geometry)
  min("maxFragmentInputComponents", Double(l.maxFragmentInputComponents), 64)
  min("maxFragmentOutputAttachments", Double(l.maxFragmentOutputAttachments), 4)
  min("maxFragmentDualSrcAttachments", Double(l.maxFragmentDualSrcAttachments), 1, unless: f.dualSrcBlend != 0)
  min("maxFragmentCombinedOutputResources", Double(l.maxFragmentCombinedOutputResources), 4)
  min("maxComputeSharedMemorySize", Double(l.maxComputeSharedMemorySize), 16384)
  for i in 0..<3 { min("maxComputeWorkGroupCount", Double(i == 0 ? l.maxComputeWorkGroupCount.0 : i == 1 ? l.maxComputeWorkGroupCount.1 : l.maxComputeWorkGroupCount.2), 65535) }
  min("maxComputeWorkGroupInvocations", Double(l.maxComputeWorkGroupInvocations), 128)
  min("maxComputeWorkGroupSize.x", Double(l.maxComputeWorkGroupSize.0), 128)
  min("maxComputeWorkGroupSize.y", Double(l.maxComputeWorkGroupSize.1), 128)
  min("maxComputeWorkGroupSize.z", Double(l.maxComputeWorkGroupSize.2), 64)
  min("subPixelPrecisionBits", Double(l.subPixelPrecisionBits), 4)
  min("subTexelPrecisionBits", Double(l.subTexelPrecisionBits), 4)
  min("mipmapPrecisionBits", Double(l.mipmapPrecisionBits), 4)
  min("maxDrawIndexedIndexValue", Double(l.maxDrawIndexedIndexValue), Double(UInt32.max), unless: f.fullDrawIndexUint32 != 0, off: Double((1 << 24) - 1))
  min("maxDrawIndirectCount", Double(l.maxDrawIndirectCount), 65535, unless: f.multiDrawIndirect != 0, off: 1)
  min("maxSamplerLodBias", Double(l.maxSamplerLodBias), 2)
  min("maxSamplerAnisotropy", Double(l.maxSamplerAnisotropy), 16, unless: f.samplerAnisotropy != 0)
  min("maxViewports", Double(l.maxViewports), 16, unless: f.multiViewport != 0, off: 1)
  min("maxViewportDimensions.0", Double(l.maxViewportDimensions.0), 4096)
  min("maxViewportDimensions.1", Double(l.maxViewportDimensions.1), 4096)
  max("viewportBoundsRange.0", Double(l.viewportBoundsRange.0), -8192)
  min("viewportBoundsRange.1", Double(l.viewportBoundsRange.1), 8191)
  min("minMemoryMapAlignment", Double(l.minMemoryMapAlignment), 64)
  pot("minMemoryMapAlignment", UInt64(l.minMemoryMapAlignment))
  for (name, v) in [("minTexelBufferOffsetAlignment", l.minTexelBufferOffsetAlignment),
                    ("minUniformBufferOffsetAlignment", l.minUniformBufferOffsetAlignment),
                    ("minStorageBufferOffsetAlignment", l.minStorageBufferOffsetAlignment)] {
    min(name, Double(v), 1)
    max(name, Double(v), 256)
    pot(name, v)
  }
  max("minTexelOffset", Double(l.minTexelOffset), -8)
  min("maxTexelOffset", Double(l.maxTexelOffset), 7)
  max("minTexelGatherOffset", Double(l.minTexelGatherOffset), -8, unless: f.shaderImageGatherExtended != 0, off: 0)
  min("maxTexelGatherOffset", Double(l.maxTexelGatherOffset), 7, unless: f.shaderImageGatherExtended != 0, off: 0)
  max("minInterpolationOffset", Double(l.minInterpolationOffset), -0.5, unless: f.sampleRateShading != 0, off: 0)
  min("maxInterpolationOffset", Double(l.maxInterpolationOffset), 0.5 - 1 / pow(2, Double(l.subPixelInterpolationOffsetBits)),
      unless: f.sampleRateShading != 0, off: 0)
  min("subPixelInterpolationOffsetBits", Double(l.subPixelInterpolationOffsetBits), 4, unless: f.sampleRateShading != 0)
  min("maxFramebufferWidth", Double(l.maxFramebufferWidth), 4096)
  min("maxFramebufferHeight", Double(l.maxFramebufferHeight), 4096)
  let one4 = VK_SAMPLE_COUNT_1_BIT.rawValue | VK_SAMPLE_COUNT_4_BIT.rawValue
  bits("framebufferColorSampleCounts", l.framebufferColorSampleCounts, one4)
  bits("framebufferDepthSampleCounts", l.framebufferDepthSampleCounts, one4)
  bits("framebufferStencilSampleCounts", l.framebufferStencilSampleCounts, one4)
  bits("framebufferNoAttachmentsSampleCounts", l.framebufferNoAttachmentsSampleCounts, one4)
  min("maxColorAttachments", Double(l.maxColorAttachments), 4)
  bits("sampledImageColorSampleCounts", l.sampledImageColorSampleCounts, one4)
  bits("sampledImageIntegerSampleCounts", l.sampledImageIntegerSampleCounts, VK_SAMPLE_COUNT_1_BIT.rawValue)
  bits("sampledImageDepthSampleCounts", l.sampledImageDepthSampleCounts, one4)
  bits("sampledImageStencilSampleCounts", l.sampledImageStencilSampleCounts, one4)
  bits("storageImageSampleCounts", l.storageImageSampleCounts, one4, unless: f.shaderStorageImageMultisample != 0, off: 1)
  min("maxSampleMaskWords", Double(l.maxSampleMaskWords), 1)
  min("maxClipDistances", Double(l.maxClipDistances), 8, unless: f.shaderClipDistance != 0)
  min("maxCullDistances", Double(l.maxCullDistances), 8, unless: f.shaderCullDistance != 0)
  min("maxCombinedClipAndCullDistances", Double(l.maxCombinedClipAndCullDistances), 8, unless: f.shaderClipDistance != 0)
  min("discreteQueuePriorities", Double(l.discreteQueuePriorities), 2)
  min("pointSizeRange.0", Double(l.pointSizeRange.0), 0, unless: f.largePoints != 0, off: 1)
  max("pointSizeRange.0", Double(l.pointSizeRange.0), 1, unless: f.largePoints != 0, off: 1)
  min("pointSizeRange.1", Double(l.pointSizeRange.1), 64 - Double(l.pointSizeGranularity), unless: f.largePoints != 0, off: 1)
  min("lineWidthRange.0", Double(l.lineWidthRange.0), 0, unless: f.wideLines != 0, off: 1)
  max("lineWidthRange.0", Double(l.lineWidthRange.0), 1, unless: f.wideLines != 0, off: 1)
  min("lineWidthRange.1", Double(l.lineWidthRange.1), 8 - Double(l.lineWidthGranularity), unless: f.wideLines != 0, off: 1)
  max("pointSizeGranularity", Double(l.pointSizeGranularity), 1, unless: f.largePoints != 0, off: 0)
  max("lineWidthGranularity", Double(l.lineWidthGranularity), 1, unless: f.wideLines != 0, off: 0)
  pot("optimalBufferCopyOffsetAlignment", l.optimalBufferCopyOffsetAlignment)
  pot("optimalBufferCopyRowPitchAlignment", l.optimalBufferCopyRowPitchAlignment)
  min("nonCoherentAtomSize", Double(l.nonCoherentAtomSize), 1)
  max("nonCoherentAtomSize", Double(l.nonCoherentAtomSize), 256)
  pot("nonCoherentAtomSize", l.nonCoherentAtomSize)
  return failures
}

extension VulkanCoreDriverTests {
  // MARK: The CTS's tables

  @Test func theLimitsTheCtsTablesCheckHoldOnEveryDeviceTheLayerIsPutOver() throws {
    // A device as the Mali backend describes itself, and one with the features the rows depend on besides.
    var all = maliLikeLimits()
    all.features.geometryShader = true
    all.features.tessellation = true
    all.features.shaderClipDistance = true
    all.features.shaderCullDistance = true
    all.features.shaderImageGatherExtended = true
    all.features.multiViewport = true
    all.maxViewports = 16
    for (name, vk) in [("mali", VK(gpu: FakeGPU(limits: maliLikeLimits()))), ("every feature", VK(gpu: FakeGPU(limits: all)))] {
      #expect(ctsLimitFailures(vk) == [], "\(name)")
    }
  }

  @Test func theLimitsThatNeedMoreThanTheFirstGuessAreTheDevicesNumbers() throws {
    let vk = VK(gpu: FakeGPU(limits: maliLikeLimits()))
    var p = VkPhysicalDeviceProperties()
    vk.fn("vkGetPhysicalDeviceProperties", PFN_vkGetPhysicalDeviceProperties.self)(vk.physical, &p)
    // Sixteen vertex bindings, as many sampler objects as the heap has slots, and the interpolation limits of a device with sample shading.
    #expect(p.limits.maxVertexInputBindings == 16)
    #expect(p.limits.maxSamplerAllocationCount == 4096 && p.limits.maxPerStageDescriptorSamplers == 4096)
    #expect(p.limits.minInterpolationOffset == -0.5 && p.limits.maxInterpolationOffset == 0.4375 && p.limits.subPixelInterpolationOffsetBits == 4)
    // A device without the feature leaves them at zero.
    let old = VK()
    old.fn("vkGetPhysicalDeviceProperties", PFN_vkGetPhysicalDeviceProperties.self)(old.physical, &p)
    #expect(p.limits.minInterpolationOffset == 0 && p.limits.subPixelInterpolationOffsetBits == 0)
  }

  @Test func aDeviceThatSaysItsInterpolationOffsetsIsReportedAsItSaysThem() throws {
    // Eight bits below the pixel, from the pixel's first corner to the last step: what the Mali core says.
    var l = maliLikeLimits()
    l.minInterpolationOffset = -0.5
    l.subPixelInterpolationOffsetBits = 8
    l.maxInterpolationOffset = 0.5 - 1.0 / 256
    let vk = VK(gpu: FakeGPU(limits: l))
    var p = VkPhysicalDeviceProperties()
    vk.fn("vkGetPhysicalDeviceProperties", PFN_vkGetPhysicalDeviceProperties.self)(vk.physical, &p)
    #expect(p.limits.minInterpolationOffset == -0.5 && p.limits.subPixelInterpolationOffsetBits == 8)
    #expect(p.limits.maxInterpolationOffset == 0.5 - 1.0 / 256)
    #expect(ctsLimitFailures(vk) == [])
    // A maximum past what the bits make is brought back to the last step (the CTS's table: 0.5 less a step).
    l.maxInterpolationOffset = 0.5
    let high = VK(gpu: FakeGPU(limits: l))
    high.fn("vkGetPhysicalDeviceProperties", PFN_vkGetPhysicalDeviceProperties.self)(high.physical, &p)
    #expect(p.limits.maxInterpolationOffset == 0.5 - 1.0 / 256)
  }

  /// The features Vulkan 1.3 makes mandatory (the CTS's vkMandatoryFeatures.inl for the layer's version), less the robustness ones
  /// another change covers, by the structure that holds them and the aggregate: a device with the capabilities has every one, and
  /// the two agree.
  @Test func theMandatory13FeaturesAreReportedWhereTheDeviceHasWhatTheyNeed() throws {
    let vk = VK(gpu: FakeGPU(limits: maliLikeLimits()))
    var v11 = VkPhysicalDeviceVulkan11Features()
    v11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES
    var v12 = VkPhysicalDeviceVulkan12Features()
    v12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES
    var v13 = VkPhysicalDeviceVulkan13Features()
    v13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES
    var imageless = VkPhysicalDeviceImagelessFramebufferFeatures()
    imageless.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGELESS_FRAMEBUFFER_FEATURES
    var uniform = VkPhysicalDeviceUniformBufferStandardLayoutFeatures()
    uniform.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_UNIFORM_BUFFER_STANDARD_LAYOUT_FEATURES
    var extended = VkPhysicalDeviceShaderSubgroupExtendedTypesFeatures()
    extended.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_SUBGROUP_EXTENDED_TYPES_FEATURES
    var separate = VkPhysicalDeviceSeparateDepthStencilLayoutsFeatures()
    separate.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SEPARATE_DEPTH_STENCIL_LAYOUTS_FEATURES
    var terminate = VkPhysicalDeviceShaderTerminateInvocationFeatures()
    terminate.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_TERMINATE_INVOCATION_FEATURES
    var cache = VkPhysicalDevicePipelineCreationCacheControlFeatures()
    cache.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PIPELINE_CREATION_CACHE_CONTROL_FEATURES
    var zero = VkPhysicalDeviceZeroInitializeWorkgroupMemoryFeatures()
    zero.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ZERO_INITIALIZE_WORKGROUP_MEMORY_FEATURES
    var size = VkPhysicalDeviceSubgroupSizeControlFeatures()
    size.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_SIZE_CONTROL_FEATURES
    var dot = VkPhysicalDeviceShaderIntegerDotProductFeatures()
    dot.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SHADER_INTEGER_DOT_PRODUCT_FEATURES
    var m4 = VkPhysicalDeviceMaintenance4Features()
    m4.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_4_FEATURES
    var model = VkPhysicalDeviceVulkanMemoryModelFeatures()
    model.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_MEMORY_MODEL_FEATURES
    var block = VkPhysicalDeviceInlineUniformBlockFeatures()
    block.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_INLINE_UNIFORM_BLOCK_FEATURES
    var chain: [UnsafeMutableRawPointer] = []
    withUnsafeMutablePointer(to: &v11) { p11 in
      withUnsafeMutablePointer(to: &v12) { p12 in
        withUnsafeMutablePointer(to: &v13) { p13 in
          withUnsafeMutablePointer(to: &imageless) { a in
            withUnsafeMutablePointer(to: &uniform) { b in
              withUnsafeMutablePointer(to: &extended) { c in
                withUnsafeMutablePointer(to: &separate) { d in
                  withUnsafeMutablePointer(to: &terminate) { e in
                    withUnsafeMutablePointer(to: &cache) { f in
                      withUnsafeMutablePointer(to: &zero) { g in
                        withUnsafeMutablePointer(to: &size) { h in
                          withUnsafeMutablePointer(to: &dot) { i in
                            withUnsafeMutablePointer(to: &m4) { j in
                              withUnsafeMutablePointer(to: &model) { k in
                                withUnsafeMutablePointer(to: &block) { m in
                                  chain = [UnsafeMutableRawPointer(p11), UnsafeMutableRawPointer(p12), UnsafeMutableRawPointer(p13),
                                           UnsafeMutableRawPointer(a), UnsafeMutableRawPointer(b), UnsafeMutableRawPointer(c),
                                           UnsafeMutableRawPointer(d), UnsafeMutableRawPointer(e), UnsafeMutableRawPointer(f),
                                           UnsafeMutableRawPointer(g), UnsafeMutableRawPointer(h), UnsafeMutableRawPointer(i),
                                           UnsafeMutableRawPointer(j), UnsafeMutableRawPointer(k), UnsafeMutableRawPointer(m)]
                                  for n in 0..<chain.count - 1 { chain[n].storeBytes(of: chain[n + 1], toByteOffset: 8, as: UnsafeMutableRawPointer?.self) }
                                  var f2 = VkPhysicalDeviceFeatures2()
                                  f2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2
                                  f2.pNext = chain[0]
                                  vk.fn("vkGetPhysicalDeviceFeatures2", PFN_vkGetPhysicalDeviceFeatures2.self)(vk.physical, &f2)
                                }
                              }
                            }
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    // 1.2.
    #expect(v12.imagelessFramebuffer == 1 && imageless.imagelessFramebuffer == 1)
    #expect(v12.uniformBufferStandardLayout == 1 && uniform.uniformBufferStandardLayout == 1)
    #expect(v12.shaderSubgroupExtendedTypes == 1 && extended.shaderSubgroupExtendedTypes == 1)
    #expect(v12.separateDepthStencilLayouts == 1 && separate.separateDepthStencilLayouts == 1)
    #expect(v12.subgroupBroadcastDynamicId == 1)
    #expect(v12.vulkanMemoryModel == 1 && v12.vulkanMemoryModelDeviceScope == 1)
    #expect(model.vulkanMemoryModel == 1 && model.vulkanMemoryModelDeviceScope == 1)
    // 1.3.
    #expect(v13.shaderTerminateInvocation == 1 && terminate.shaderTerminateInvocation == 1)
    #expect(v13.shaderDemoteToHelperInvocation == 1)
    #expect(v13.pipelineCreationCacheControl == 1 && cache.pipelineCreationCacheControl == 1)
    #expect(v13.shaderZeroInitializeWorkgroupMemory == 1 && zero.shaderZeroInitializeWorkgroupMemory == 1)
    #expect(v13.subgroupSizeControl == 1 && v13.computeFullSubgroups == 1 && size.subgroupSizeControl == 1 && size.computeFullSubgroups == 1)
    #expect(v13.shaderIntegerDotProduct == 1 && dot.shaderIntegerDotProduct == 1)
    #expect(v13.maintenance4 == 1 && m4.maintenance4 == 1)
    #expect(v13.inlineUniformBlock == 1 && block.inlineUniformBlock == 1 && block.descriptorBindingInlineUniformBlockUpdateAfterBind == 0)
    // The ones the layer never says it has.
    #expect(v12.descriptorIndexing == 0 && v13.descriptorBindingInlineUniformBlockUpdateAfterBind == 0)
  }

  @Test func aFeatureTheDeviceLacksTheWordsForIsOffWhateverTheLayerDoes() throws {
    // No subgroup operations: no broadcast, no extended types, no size control. The fake core device has none of the compiler's.
    let vk = VK()
    var v12 = VkPhysicalDeviceVulkan12Features()
    v12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES
    var v13 = VkPhysicalDeviceVulkan13Features()
    v13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES
    withUnsafeMutablePointer(to: &v13) { p13 in
      v12.pNext = UnsafeMutableRawPointer(p13)
      var f2 = VkPhysicalDeviceFeatures2()
      f2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2
      withUnsafeMutablePointer(to: &v12) { p12 in
        f2.pNext = UnsafeMutableRawPointer(p12)
        vk.fn("vkGetPhysicalDeviceFeatures2", PFN_vkGetPhysicalDeviceFeatures2.self)(vk.physical, &f2)
      }
    }
    #expect(v12.subgroupBroadcastDynamicId == 0 && v12.shaderSubgroupExtendedTypes == 0 && v12.vulkanMemoryModel == 0)
    #expect(v13.shaderTerminateInvocation == 0 && v13.shaderIntegerDotProduct == 0 && v13.shaderZeroInitializeWorkgroupMemory == 0)
    #expect(v13.subgroupSizeControl == 0 && v13.computeFullSubgroups == 0)
    // What the layer does itself is on whatever the device is.
    #expect(v12.imagelessFramebuffer == 1 && v13.maintenance4 == 1 && v13.inlineUniformBlock == 1 && v13.pipelineCreationCacheControl == 1)
  }

  @Test func theSubgroupSizeIsOneNumberAComputePipelineMayRequire() throws {
    let vk = VK(gpu: FakeGPU(limits: maliLikeLimits()))
    var p13 = VkPhysicalDeviceVulkan13Properties()
    p13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES
    var p11 = VkPhysicalDeviceVulkan11Properties()
    p11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES
    withUnsafeMutablePointer(to: &p13) { q in
      p11.pNext = UnsafeMutableRawPointer(q)
      withUnsafeMutablePointer(to: &p11) { p in
        var p2 = VkPhysicalDeviceProperties2()
        p2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2
        p2.pNext = UnsafeMutableRawPointer(p)
        vk.fn("vkGetPhysicalDeviceProperties2", PFN_vkGetPhysicalDeviceProperties2.self)(vk.physical, &p2)
      }
    }
    #expect(p13.minSubgroupSize == 16 && p13.maxSubgroupSize == 16 && p11.subgroupSize == 16)
    #expect(p13.requiredSubgroupSizeStages == VK_SHADER_STAGE_COMPUTE_BIT.rawValue)
    #expect(p13.maxComputeWorkgroupSubgroups >= 4)
    // Every subgroup operation the compiler lowers: basic, vote, arithmetic, ballot, shuffle, relative, clustered and quad.
    #expect(p11.subgroupSupportedOperations == 0xFF)
    // The 1.3 numbers: a buffer of 1 GiB, and inline uniform blocks.
    #expect(p13.maxBufferSize >= 1 << 30)
    #expect(p13.maxInlineUniformBlockSize >= 256 && p13.maxInlineUniformTotalSize >= 256)
    #expect(p13.maxPerStageDescriptorInlineUniformBlocks >= 4 && p13.maxDescriptorSetInlineUniformBlocks >= 4)
  }

  // MARK: Imageless framebuffers

  @Test func anImagelessFramebufferTakesItsViewsFromTheBeginOfEveryPass() throws {
    let vk = VK()
    let pass = renderPass(vk)
    let colorUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT.rawValue | VK_IMAGE_USAGE_TRANSFER_SRC_BIT.rawValue
    let first = vk.image(usage: colorUsage)
    let second = vk.image(usage: colorUsage)
    var views: [VkImageView?] = [vk.view(first), vk.view(second)]

    var out: VkFramebuffer?
    var info = VkFramebufferCreateInfo()
    info.sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO
    info.flags = VK_FRAMEBUFFER_CREATE_IMAGELESS_BIT.rawValue
    info.renderPass = pass
    info.attachmentCount = 1
    info.width = 4
    info.height = 4
    info.layers = 1
    #expect(vk.fn("vkCreateFramebuffer", PFN_vkCreateFramebuffer.self)(vk.device, &info, nil, &out) == VK_SUCCESS)

    let cp = vk.commandPool()
    let cb = vk.commandBuffer(cp)
    vk.begin(cb)
    for v in 0..<2 {
      var attachments = VkRenderPassAttachmentBeginInfo()
      attachments.sType = VK_STRUCTURE_TYPE_RENDER_PASS_ATTACHMENT_BEGIN_INFO
      attachments.attachmentCount = 1
      var clear = VkClearValue()
      unsafe clear.color.float32 = (0.25, 0.5, 0.75, 1)
      withUnsafePointer(to: &views[v]) { vp in
        attachments.pAttachments = vp
        withUnsafePointer(to: &attachments) { ap in
          var begin = VkRenderPassBeginInfo()
          begin.sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO
          begin.pNext = UnsafeRawPointer(ap)
          begin.renderPass = pass
          begin.framebuffer = out
          begin.renderArea = VkRect2D(offset: VkOffset2D(x: 0, y: 0), extent: VkExtent2D(width: 4, height: 4))
          begin.clearValueCount = 1
          withUnsafePointer(to: &clear) { cp in
            begin.pClearValues = cp
            vk.fn("vkCmdBeginRenderPass", PFN_vkCmdBeginRenderPass.self)(cb, &begin, VK_SUBPASS_CONTENTS_INLINE)
          }
        }
      }
      vk.fn("vkCmdEndRenderPass", PFN_vkCmdEndRenderPass.self)(cb)
    }
    #expect(vk.end(cb) == VK_SUCCESS)
    #expect(vk.submit([cb]) == VK_SUCCESS)
    // Each pass drew into the view its own begin named, though the framebuffer is one.
    var targets: [UInt64] = []
    for c in vk.gpu.submitted[0].list.commands {
      if case .beginRendering(let r) = c { targets.append(r.colors[0].view.image.handle) }
    }
    #expect(targets == [vk.gpu.images[0].handle, vk.gpu.images[1].handle])
  }

  // MARK: Pipeline creation cache control

  @Test func pipelinesThatFailRatherThanCompileAreNotMadeAndTheBatchMayStopAtThem() throws {
    let vk = VK()
    let layout = vk.pipelineLayout([])
    let module = vk.shaderModule()
    func batch(_ flags: [UInt32]) -> (VkResult, [VkPipeline?]) {
      var infos: [VkComputePipelineCreateInfo] = []
      var out = [VkPipeline?](repeating: nil, count: flags.count)
      var result = VK_SUCCESS
      "main".withCString { name in
        for f in flags {
          var info = VkComputePipelineCreateInfo()
          info.sType = VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO
          info.flags = f
          info.stage = VkPipelineShaderStageCreateInfo(sType: VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, pNext: nil, flags: 0,
                                                       stage: VK_SHADER_STAGE_COMPUTE_BIT, module: module, pName: name, pSpecializationInfo: nil)
          info.layout = layout
          infos.append(info)
        }
        result = vk.fn("vkCreateComputePipelines", PFN_vkCreateComputePipelines.self)(vk.device, nil, UInt32(infos.count), &infos, nil, &out)
      }
      return (result, out)
    }
    let none: UInt32 = 0
    let fail = VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT.rawValue
    let early = fail | VK_PIPELINE_CREATE_EARLY_RETURN_ON_FAILURE_BIT.rawValue
    // The cache keeps nothing, so a pipeline that must not compile is one the layer reports as needing to.
    var (r, made) = batch([fail])
    #expect(r == VK_PIPELINE_COMPILE_REQUIRED && made[0] == nil)
    // Without the early return, the others are made.
    (r, made) = batch([none, fail, none])
    #expect(r == VK_PIPELINE_COMPILE_REQUIRED && made[0] != nil && made[1] == nil && made[2] != nil)
    // With it, the pipelines after the failed one are null.
    (r, made) = batch([none, early, none])
    #expect(r == VK_PIPELINE_COMPILE_REQUIRED && made[0] != nil && made[1] == nil && made[2] == nil)
    (r, made) = batch([none, none])
    #expect(r == VK_SUCCESS && made[0] != nil && made[1] != nil)
  }

  // MARK: Sixteen vertex bindings

  @Test func vertexBindingsPastTheEighthAreInTheRootBlockToo() throws {
    let vk = VK()
    let pass = renderPass(vk)
    let colorUsage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT.rawValue | VK_IMAGE_USAGE_TRANSFER_SRC_BIT.rawValue
    let fb = framebuffer(vk, pass, vk.view(vk.image(usage: colorUsage)), 4)
    let layout = vk.pipelineLayout([])
    let (made, pipeline) = graphicsPipeline(vk, layout, pass)
    #expect(made == VK_SUCCESS)
    let memory = vk.allocate(MemoryTypes.upload, 4096)
    let buffers = (0..<3).map { vk.buffer(64, usage: VK_BUFFER_USAGE_VERTEX_BUFFER_BIT.rawValue, in: memory, at: 256 * $0) }
    let cp = vk.commandPool()
    let cb = vk.commandBuffer(cp)
    vk.begin(cb)
    beginPass(vk, cb, pass, fb, size: 4, clear: [0, 0, 0, 1])
    vk.fn("vkCmdBindPipeline", PFN_vkCmdBindPipeline.self)(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline)
    // Bindings 7, 8 and 15: the last of the low array, the first and the last of the high one.
    var one: [VkBuffer?] = [buffers[0]]
    var two: [VkBuffer?] = [buffers[1]]
    var three: [VkBuffer?] = [buffers[2]]
    var offset: [UInt64] = [0]
    vk.fn("vkCmdBindVertexBuffers", PFN_vkCmdBindVertexBuffers.self)(cb, 7, 1, &one, &offset)
    vk.fn("vkCmdBindVertexBuffers", PFN_vkCmdBindVertexBuffers.self)(cb, 8, 1, &two, &offset)
    vk.fn("vkCmdBindVertexBuffers", PFN_vkCmdBindVertexBuffers.self)(cb, 15, 1, &three, &offset)
    var viewport = VkViewport(x: 0, y: 0, width: 4, height: 4, minDepth: 0, maxDepth: 1)
    var scissor = VkRect2D(offset: VkOffset2D(x: 0, y: 0), extent: VkExtent2D(width: 4, height: 4))
    vk.fn("vkCmdSetViewport", PFN_vkCmdSetViewport.self)(cb, 0, 1, &viewport)
    vk.fn("vkCmdSetScissor", PFN_vkCmdSetScissor.self)(cb, 0, 1, &scissor)
    vk.fn("vkCmdDraw", PFN_vkCmdDraw.self)(cb, 3, 1, 0, 0)
    vk.fn("vkCmdEndRenderPass", PFN_vkCmdEndRenderPass.self)(cb)
    #expect(vk.end(cb) == VK_SUCCESS)
    #expect(vk.submit([cb]) == VK_SUCCESS)
    let draw = try #require(vk.gpu.submitted[0].list.draws.first)
    func word(_ i: Int) -> UInt64 { vk.gpu.read(draw.root + UInt64(RootBlock.vertexBufferOffset(i)), as: UInt64.self) }
    #expect(word(7) == vk.address(of: buffers[0]) && word(8) == vk.address(of: buffers[1]) && word(15) == vk.address(of: buffers[2]))
    #expect(word(0) == 0 && word(9) == 0 && word(14) == 0)
    // The block holds the push constants and the dynamic offsets where they were, and the high bindings after them.
    #expect(RootBlock.vertexBufferOffset(7) == 88 && RootBlock.vertexBufferOffset(8) == RootBlock.dynamicOffsetsOffset + 64)
    #expect(RootBlock.size == RootBlock.vertexBufferOffset(15) + 8)
  }

  // MARK: Inline uniform blocks

  private func inlineSetLayout(_ vk: VK, blocks: [(UInt32, UInt32)], extra: [(UInt32, VkDescriptorType, UInt32)] = []) -> VkDescriptorSetLayout? {
    let b =
      blocks.map { VkDescriptorSetLayoutBinding(binding: $0.0, descriptorType: VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK, descriptorCount: $0.1,
                                                stageFlags: VK_SHADER_STAGE_ALL.rawValue, pImmutableSamplers: nil) }
      + extra.map { VkDescriptorSetLayoutBinding(binding: $0.0, descriptorType: $0.1, descriptorCount: $0.2,
                                                 stageFlags: VK_SHADER_STAGE_ALL.rawValue, pImmutableSamplers: nil) }
    var out: VkDescriptorSetLayout?
    b.withUnsafeBufferPointer { bp in
      var info = VkDescriptorSetLayoutCreateInfo()
      info.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO
      info.bindingCount = UInt32(b.count)
      info.pBindings = bp.baseAddress
      #expect(vk.fn("vkCreateDescriptorSetLayout", PFN_vkCreateDescriptorSetLayout.self)(vk.device, &info, nil, &out) == VK_SUCCESS)
    }
    return out
  }

  @Test func anInlineUniformBlockIsAUniformBufferOverBytesOfTheSetsOwnRecord() throws {
    let vk = VK()
    // Binding 0 of 16 bytes, binding 1 a plain uniform buffer, binding 2 of 40 bytes (rounded to 48 in the record).
    let layout = inlineSetLayout(vk, blocks: [(0, 16), (2, 40)], extra: [(1, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1)])
    let object = try #require(Handle.get(layout, SetLayoutObject.self))
    let lowering = object.layout
    // The shader sees uniform buffers, one descriptor each; the record is the descriptor and then the block's bytes, in binding order.
    #expect(lowering.bindings.map(\.kind) == [.uniformBuffer, .uniformBuffer, .uniformBuffer] && lowering.bindings.map(\.count) == [1, 1, 1])
    #expect(lowering.offsets == [0, 32, 48] && lowering.size == 48 + 16 + 48)

    var sizes = [VkDescriptorPoolSize(type: VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK, descriptorCount: 56),
                 VkDescriptorPoolSize(type: VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, descriptorCount: 1)]
    var blocks = VkDescriptorPoolInlineUniformBlockCreateInfo()
    blocks.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_INLINE_UNIFORM_BLOCK_CREATE_INFO
    blocks.maxInlineUniformBlockBindings = 2
    var pool: VkDescriptorPool?
    withUnsafePointer(to: &blocks) { bp in
      var info = VkDescriptorPoolCreateInfo()
      info.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO
      info.pNext = UnsafeRawPointer(bp)
      info.maxSets = 1
      info.poolSizeCount = 2
      sizes.withUnsafeBufferPointer { sp in
        info.pPoolSizes = sp.baseAddress
        #expect(vk.fn("vkCreateDescriptorPool", PFN_vkCreateDescriptorPool.self)(vk.device, &info, nil, &pool) == VK_SUCCESS)
      }
    }
    let (made, set) = vk.allocateSet(pool, layout)
    #expect(made == VK_SUCCESS)
    let record = try #require(Handle.get(set, DescriptorSetObject.self))
    let base = try #require(record.pointer)
    // Allocation made the descriptors: each block's address is its bytes' own, and its range their count.
    #expect(base.load(as: UInt64.self) == record.address + 16 && base.load(fromByteOffset: 8, as: UInt64.self) == 16)
    #expect(base.load(fromByteOffset: 48, as: UInt64.self) == record.address + 64 && base.load(fromByteOffset: 56, as: UInt64.self) == 40)

    // A write at a byte offset of the block: dstArrayElement is the offset, descriptorCount the bytes, the data in the chain.
    var data: [UInt32] = [0x1111_1111, 0x2222_2222, 0x3333_3333]
    data.withUnsafeBytes { raw in
      var inline = VkWriteDescriptorSetInlineUniformBlock()
      inline.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_INLINE_UNIFORM_BLOCK
      inline.dataSize = 12
      inline.pData = raw.baseAddress
      withUnsafePointer(to: &inline) { ip in
        var w = VkWriteDescriptorSet()
        w.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET
        w.pNext = UnsafeRawPointer(ip)
        w.dstSet = set
        w.dstBinding = 0
        w.dstArrayElement = 4
        w.descriptorCount = 12
        w.descriptorType = VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK
        vk.fn("vkUpdateDescriptorSets", PFN_vkUpdateDescriptorSets.self)(vk.device, 1, &w, 0, nil)
      }
    }
    #expect(base.load(fromByteOffset: 16, as: UInt32.self) == 0)
    #expect(base.load(fromByteOffset: 20, as: UInt32.self) == 0x1111_1111 && base.load(fromByteOffset: 24, as: UInt32.self) == 0x2222_2222)
    #expect(base.load(fromByteOffset: 28, as: UInt32.self) == 0x3333_3333)
    // A write past the block's end changes nothing.
    data.withUnsafeBytes { raw in
      var inline = VkWriteDescriptorSetInlineUniformBlock()
      inline.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET_INLINE_UNIFORM_BLOCK
      inline.dataSize = 12
      inline.pData = raw.baseAddress
      withUnsafePointer(to: &inline) { ip in
        var w = VkWriteDescriptorSet()
        w.sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET
        w.pNext = UnsafeRawPointer(ip)
        w.dstSet = set
        w.dstBinding = 0
        w.dstArrayElement = 8
        w.descriptorCount = 12
        w.descriptorType = VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK
        vk.fn("vkUpdateDescriptorSets", PFN_vkUpdateDescriptorSets.self)(vk.device, 1, &w, 0, nil)
      }
    }
    #expect(base.load(fromByteOffset: 28, as: UInt32.self) == 0x3333_3333)

    // A copy takes bytes from the block's offset to another's.
    var copy = VkCopyDescriptorSet()
    copy.sType = VK_STRUCTURE_TYPE_COPY_DESCRIPTOR_SET
    copy.srcSet = set
    copy.srcBinding = 0
    copy.srcArrayElement = 4
    copy.dstSet = set
    copy.dstBinding = 2
    copy.dstArrayElement = 8
    copy.descriptorCount = 8
    vk.fn("vkUpdateDescriptorSets", PFN_vkUpdateDescriptorSets.self)(vk.device, 0, nil, 1, &copy)
    #expect(base.load(fromByteOffset: 64 + 8, as: UInt32.self) == 0x1111_1111 && base.load(fromByteOffset: 64 + 12, as: UInt32.self) == 0x2222_2222)

    // A template entry: descriptorCount bytes at the entry's offset in the application's data.
    var entry = VkDescriptorUpdateTemplateEntry(dstBinding: 2, dstArrayElement: 0, descriptorCount: 8, descriptorType: VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK,
                                                offset: 4, stride: 0)
    var template: VkDescriptorUpdateTemplate?
    var tinfo = VkDescriptorUpdateTemplateCreateInfo()
    tinfo.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_UPDATE_TEMPLATE_CREATE_INFO
    tinfo.descriptorUpdateEntryCount = 1
    tinfo.templateType = VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_DESCRIPTOR_SET
    withUnsafePointer(to: &entry) { ep in
      tinfo.pDescriptorUpdateEntries = ep
      #expect(vk.fn("vkCreateDescriptorUpdateTemplate", PFN_vkCreateDescriptorUpdateTemplate.self)(vk.device, &tinfo, nil, &template) == VK_SUCCESS)
    }
    let source: [UInt32] = [9, 0xAAAA_AAAA, 0xBBBB_BBBB]
    source.withUnsafeBytes { raw in
      vk.fn("vkUpdateDescriptorSetWithTemplate", PFN_vkUpdateDescriptorSetWithTemplate.self)(vk.device, set, template, raw.baseAddress)
    }
    #expect(base.load(fromByteOffset: 64, as: UInt32.self) == 0xAAAA_AAAA && base.load(fromByteOffset: 68, as: UInt32.self) == 0xBBBB_BBBB)
  }

  @Test func inlineUniformBlocksHaveTheirLimitsAndNotADescriptorBufferLayout() throws {
    let vk = VK()
    func create(_ size: UInt32, flags: UInt32 = 0) -> VkResult {
      var b = VkDescriptorSetLayoutBinding(binding: 0, descriptorType: VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK, descriptorCount: size,
                                           stageFlags: VK_SHADER_STAGE_ALL.rawValue, pImmutableSamplers: nil)
      var info = VkDescriptorSetLayoutCreateInfo()
      info.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO
      info.flags = flags
      info.bindingCount = 1
      var out: VkDescriptorSetLayout?
      return withUnsafePointer(to: &b) { bp in
        info.pBindings = bp
        return vk.fn("vkCreateDescriptorSetLayout", PFN_vkCreateDescriptorSetLayout.self)(vk.device, &info, nil, &out)
      }
    }
    #expect(create(4) == VK_SUCCESS && create(maxInlineUniformBlockSize) == VK_SUCCESS)
    #expect(create(6) == VK_ERROR_FEATURE_NOT_PRESENT)
    #expect(create(maxInlineUniformBlockSize + 4) == VK_ERROR_FEATURE_NOT_PRESENT)
    // The descriptors of a descriptor buffer are the application's to write; an inline block has none.
    #expect(create(16, flags: VK_DESCRIPTOR_SET_LAYOUT_CREATE_DESCRIPTOR_BUFFER_BIT_EXT.rawValue) == VK_ERROR_FEATURE_NOT_PRESENT)
  }
}
