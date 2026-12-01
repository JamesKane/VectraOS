// SPDX-License-Identifier: BSD-3-Clause

// The layer's entry points, properties and features as the CTS reads them (info, api.version_check, api.get_device_proc_addr,
// api.driver_properties, api.maintenance3_check, api.tooling_info...): every command of the version the layer advertises
// resolves, a device is given only its own, the structures of 1.1 to 1.3 are written whole and agree with their parts.

import GPUCore
import Testing
import TDVulkan
@testable import VulkanCoreDriver
import VulkanLowering

/// Every command of Vulkan 1.0 to 1.3 (vk.xml's), by name.
private let commandsOfVulkan13 = """
  vkAllocateCommandBuffers vkAllocateDescriptorSets vkAllocateMemory vkBeginCommandBuffer vkBindBufferMemory vkBindBufferMemory2 \
  vkBindImageMemory vkBindImageMemory2 vkCmdBeginQuery vkCmdBeginRendering vkCmdBeginRenderPass vkCmdBeginRenderPass2 \
  vkCmdBindDescriptorSets vkCmdBindIndexBuffer vkCmdBindPipeline vkCmdBindVertexBuffers vkCmdBindVertexBuffers2 vkCmdBlitImage \
  vkCmdBlitImage2 vkCmdClearAttachments vkCmdClearColorImage vkCmdClearDepthStencilImage vkCmdCopyBuffer vkCmdCopyBuffer2 \
  vkCmdCopyBufferToImage vkCmdCopyBufferToImage2 vkCmdCopyImage vkCmdCopyImage2 vkCmdCopyImageToBuffer vkCmdCopyImageToBuffer2 \
  vkCmdCopyQueryPoolResults vkCmdDispatch vkCmdDispatchBase vkCmdDispatchIndirect vkCmdDraw vkCmdDrawIndexed vkCmdDrawIndexedIndirect \
  vkCmdDrawIndexedIndirectCount vkCmdDrawIndirect vkCmdDrawIndirectCount vkCmdEndQuery vkCmdEndRendering vkCmdEndRenderPass \
  vkCmdEndRenderPass2 vkCmdExecuteCommands vkCmdFillBuffer vkCmdNextSubpass vkCmdNextSubpass2 vkCmdPipelineBarrier vkCmdPipelineBarrier2 \
  vkCmdPushConstants vkCmdResetEvent vkCmdResetEvent2 vkCmdResetQueryPool vkCmdResolveImage vkCmdResolveImage2 vkCmdSetBlendConstants \
  vkCmdSetCullMode vkCmdSetDepthBias vkCmdSetDepthBiasEnable vkCmdSetDepthBounds vkCmdSetDepthBoundsTestEnable vkCmdSetDepthCompareOp \
  vkCmdSetDepthTestEnable vkCmdSetDepthWriteEnable vkCmdSetDeviceMask vkCmdSetEvent vkCmdSetEvent2 vkCmdSetFrontFace vkCmdSetLineWidth \
  vkCmdSetPrimitiveRestartEnable vkCmdSetPrimitiveTopology vkCmdSetRasterizerDiscardEnable vkCmdSetScissor vkCmdSetScissorWithCount \
  vkCmdSetStencilCompareMask vkCmdSetStencilOp vkCmdSetStencilReference vkCmdSetStencilTestEnable vkCmdSetStencilWriteMask \
  vkCmdSetViewport vkCmdSetViewportWithCount vkCmdUpdateBuffer vkCmdWaitEvents vkCmdWaitEvents2 vkCmdWriteTimestamp vkCmdWriteTimestamp2 \
  vkCreateBuffer vkCreateBufferView vkCreateCommandPool vkCreateComputePipelines vkCreateDescriptorPool vkCreateDescriptorSetLayout \
  vkCreateDescriptorUpdateTemplate vkCreateDevice vkCreateEvent vkCreateFence vkCreateFramebuffer vkCreateGraphicsPipelines \
  vkCreateImage vkCreateImageView vkCreateInstance vkCreatePipelineCache vkCreatePipelineLayout vkCreatePrivateDataSlot \
  vkCreateQueryPool vkCreateRenderPass vkCreateRenderPass2 vkCreateSampler vkCreateSamplerYcbcrConversion vkCreateSemaphore \
  vkCreateShaderModule vkDestroyBuffer vkDestroyBufferView vkDestroyCommandPool vkDestroyDescriptorPool vkDestroyDescriptorSetLayout \
  vkDestroyDescriptorUpdateTemplate vkDestroyDevice vkDestroyEvent vkDestroyFence vkDestroyFramebuffer vkDestroyImage \
  vkDestroyImageView vkDestroyInstance vkDestroyPipeline vkDestroyPipelineCache vkDestroyPipelineLayout vkDestroyPrivateDataSlot \
  vkDestroyQueryPool vkDestroyRenderPass vkDestroySampler vkDestroySamplerYcbcrConversion vkDestroySemaphore vkDestroyShaderModule \
  vkDeviceWaitIdle vkEndCommandBuffer vkEnumerateDeviceExtensionProperties vkEnumerateDeviceLayerProperties \
  vkEnumerateInstanceExtensionProperties vkEnumerateInstanceLayerProperties vkEnumerateInstanceVersion vkEnumeratePhysicalDeviceGroups \
  vkEnumeratePhysicalDevices vkFlushMappedMemoryRanges vkFreeCommandBuffers vkFreeDescriptorSets vkFreeMemory vkGetBufferDeviceAddress \
  vkGetBufferMemoryRequirements vkGetBufferMemoryRequirements2 vkGetBufferOpaqueCaptureAddress vkGetDescriptorSetLayoutSupport \
  vkGetDeviceBufferMemoryRequirements vkGetDeviceGroupPeerMemoryFeatures vkGetDeviceImageMemoryRequirements \
  vkGetDeviceImageSparseMemoryRequirements vkGetDeviceMemoryCommitment vkGetDeviceMemoryOpaqueCaptureAddress vkGetDeviceProcAddr \
  vkGetDeviceQueue vkGetDeviceQueue2 vkGetEventStatus vkGetFenceStatus vkGetImageMemoryRequirements vkGetImageMemoryRequirements2 \
  vkGetImageSparseMemoryRequirements vkGetImageSparseMemoryRequirements2 vkGetImageSubresourceLayout vkGetInstanceProcAddr \
  vkGetPhysicalDeviceExternalBufferProperties vkGetPhysicalDeviceExternalFenceProperties vkGetPhysicalDeviceExternalSemaphoreProperties \
  vkGetPhysicalDeviceFeatures vkGetPhysicalDeviceFeatures2 vkGetPhysicalDeviceFormatProperties vkGetPhysicalDeviceFormatProperties2 \
  vkGetPhysicalDeviceImageFormatProperties vkGetPhysicalDeviceImageFormatProperties2 vkGetPhysicalDeviceMemoryProperties \
  vkGetPhysicalDeviceMemoryProperties2 vkGetPhysicalDeviceProperties vkGetPhysicalDeviceProperties2 \
  vkGetPhysicalDeviceQueueFamilyProperties vkGetPhysicalDeviceQueueFamilyProperties2 vkGetPhysicalDeviceSparseImageFormatProperties \
  vkGetPhysicalDeviceSparseImageFormatProperties2 vkGetPhysicalDeviceToolProperties vkGetPipelineCacheData vkGetPrivateData \
  vkGetQueryPoolResults vkGetRenderAreaGranularity vkGetSemaphoreCounterValue vkInvalidateMappedMemoryRanges vkMapMemory \
  vkMergePipelineCaches vkQueueBindSparse vkQueueSubmit vkQueueSubmit2 vkQueueWaitIdle vkResetCommandBuffer vkResetCommandPool \
  vkResetDescriptorPool vkResetEvent vkResetFences vkResetQueryPool vkSetEvent vkSetPrivateData vkSignalSemaphore vkTrimCommandPool \
  vkUnmapMemory vkUpdateDescriptorSets vkUpdateDescriptorSetWithTemplate vkWaitForFences vkWaitSemaphores
  """

private func names(_ list: String) -> [String] { list.split(whereSeparator: { $0 == " " || $0.isNewline }).map { String($0) } }

private func instanceProc(_ vk: VK, _ name: String) -> UnsafeRawPointer? { name.withCString { coreGetInstanceProcAddr(vk.instance, $0) } }
private func deviceProc(_ device: VkDevice?, _ name: String) -> UnsafeRawPointer? { name.withCString { coreGetDeviceProcAddr(device, $0) } }

extension VulkanCoreDriverTests {
  // MARK: Lookup

  @Test func everyCommandOfTheAdvertisedVersionResolves() throws {
    let vk = VK()
    var missing: [String] = []
    for n in names(commandsOfVulkan13) where instanceProc(vk, n) == nil { missing.append(n) }
    #expect(missing.isEmpty, "unresolved: \(missing)")
    #expect(layerApiVersion == (1 << 22 | 3 << 12))
  }

  @Test func aDeviceIsGivenItsOwnCommandsAndNoInstanceOnes() throws {
    let vk = VK()
    var wrong: [String] = []
    for n in names(commandsOfVulkan13) {
      let isInstance = n.hasPrefix("vkGetPhysicalDevice") || [
        "vkCreateInstance", "vkDestroyInstance", "vkEnumeratePhysicalDevices", "vkEnumeratePhysicalDeviceGroups", "vkCreateDevice",
        "vkEnumerateDeviceExtensionProperties", "vkEnumerateDeviceLayerProperties", "vkEnumerateInstanceVersion",
        "vkEnumerateInstanceExtensionProperties", "vkEnumerateInstanceLayerProperties", "vkGetInstanceProcAddr",
      ].contains(n)
      if (deviceProc(vk.device, n) != nil) == isInstance { wrong.append(n) }
    }
    #expect(wrong.isEmpty, "wrong level: \(wrong)")
  }

  @Test func anExtensionsCommandsAreGivenToADeviceMadeWithIt() throws {
    let vk = VK()
    // A device with no extension has none of their commands.
    for n in ["vkCreateSwapchainKHR", "vkQueuePresentKHR", "vkCmdBindDescriptorBuffersEXT", "vkGetDescriptorEXT"] {
      #expect(deviceProc(vk.device, n) == nil, "\(n) without its extension")
      #expect(instanceProc(vk, n) != nil)
    }
    // One made with them has.
    var extensions = [UnsafePointer<CChar>?](repeating: nil, count: 2)
    var made: VkDevice?
    "VK_KHR_swapchain".withCString { a in
      "VK_EXT_descriptor_buffer".withCString { b in
        extensions[0] = a
        extensions[1] = b
        var priority: Float = 1
        var q = VkDeviceQueueCreateInfo()
        q.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO
        q.queueCount = 1
        withUnsafePointer(to: &priority) { p in
          q.pQueuePriorities = p
          extensions.withUnsafeBufferPointer { e in
            var info = VkDeviceCreateInfo()
            info.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO
            info.queueCreateInfoCount = 1
            info.enabledExtensionCount = 2
            info.ppEnabledExtensionNames = e.baseAddress
            withUnsafePointer(to: &q) { qp in
              info.pQueueCreateInfos = qp
              #expect(vk.fn("vkCreateDevice", PFN_vkCreateDevice.self)(vk.physical, &info, nil, &made) == VK_SUCCESS)
            }
          }
        }
      }
    }
    for n in ["vkCreateSwapchainKHR", "vkQueuePresentKHR", "vkCmdBindDescriptorBuffersEXT", "vkGetDescriptorEXT"] {
      #expect(deviceProc(made, n) != nil, "\(n) with its extension")
    }
    vk.fn("vkDestroyDevice", PFN_vkDestroyDevice.self)(made, nil)
  }

  @Test func anInstanceWithALayerNameIsRefusedAndMadeNone() throws {
    let vk = VK()
    var made: VkInstance?
    "VK_LAYER_nothing".withCString { name in
      var names: [UnsafePointer<CChar>?] = [name]
      names.withUnsafeBufferPointer { n in
        var info = VkInstanceCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO
        info.enabledLayerCount = 1
        info.ppEnabledLayerNames = n.baseAddress
        #expect(vk.fn("vkCreateInstance", PFN_vkCreateInstance.self)(&info, nil, &made) == VK_ERROR_LAYER_NOT_PRESENT)
      }
    }
    #expect(made == nil)
  }

  // MARK: Groups, external handles, tools

  @Test func oneDeviceMakesOneGroupOfOne() throws {
    let vk = VK()
    var n: UInt32 = 0
    let enumerate = vk.fn("vkEnumeratePhysicalDeviceGroups", PFN_vkEnumeratePhysicalDeviceGroups.self)
    #expect(enumerate(vk.instance, &n, nil) == VK_SUCCESS)
    #expect(n == 1)
    var group = VkPhysicalDeviceGroupProperties()
    group.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_GROUP_PROPERTIES
    n = 1
    #expect(enumerate(vk.instance, &n, &group) == VK_SUCCESS)
    #expect(group.physicalDeviceCount == 1)
    #expect(group.subsetAllocation == 0)
    let first = withUnsafeBytes(of: group.physicalDevices) { $0.load(as: OpaquePointer?.self) }
    #expect(first == vk.physical)
    var peer: VkPeerMemoryFeatureFlags = 0xFF
    vk.fn("vkGetDeviceGroupPeerMemoryFeatures", PFN_vkGetDeviceGroupPeerMemoryFeatures.self)(vk.device, 0, 0, 0, &peer)
    #expect(peer == 0)
  }

  @Test func noHandleTypeIsExternalAndNoToolIsListed() throws {
    let vk = VK()
    var fenceInfo = VkPhysicalDeviceExternalFenceInfo()
    fenceInfo.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_FENCE_INFO
    fenceInfo.handleType = VK_EXTERNAL_FENCE_HANDLE_TYPE_OPAQUE_FD_BIT
    var fence = VkExternalFenceProperties()
    fence.sType = VK_STRUCTURE_TYPE_EXTERNAL_FENCE_PROPERTIES
    fence.compatibleHandleTypes = 0xFF
    fence.externalFenceFeatures = 0xFF
    vk.fn("vkGetPhysicalDeviceExternalFenceProperties", PFN_vkGetPhysicalDeviceExternalFenceProperties.self)(vk.physical, &fenceInfo, &fence)
    #expect(fence.compatibleHandleTypes == 0 && fence.externalFenceFeatures == 0 && fence.exportFromImportedHandleTypes == 0)

    var semaphoreInfo = VkPhysicalDeviceExternalSemaphoreInfo()
    semaphoreInfo.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO
    semaphoreInfo.handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_OPAQUE_FD_BIT
    var semaphore = VkExternalSemaphoreProperties()
    semaphore.sType = VK_STRUCTURE_TYPE_EXTERNAL_SEMAPHORE_PROPERTIES
    semaphore.compatibleHandleTypes = 0xFF
    vk.fn("vkGetPhysicalDeviceExternalSemaphoreProperties", PFN_vkGetPhysicalDeviceExternalSemaphoreProperties.self)(vk.physical, &semaphoreInfo, &semaphore)
    #expect(semaphore.compatibleHandleTypes == 0 && semaphore.externalSemaphoreFeatures == 0)

    var bufferInfo = VkPhysicalDeviceExternalBufferInfo()
    bufferInfo.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_BUFFER_INFO
    bufferInfo.handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_OPAQUE_FD_BIT
    var buffer = VkExternalBufferProperties()
    buffer.sType = VK_STRUCTURE_TYPE_EXTERNAL_BUFFER_PROPERTIES
    buffer.externalMemoryProperties.compatibleHandleTypes = 0xFF
    vk.fn("vkGetPhysicalDeviceExternalBufferProperties", PFN_vkGetPhysicalDeviceExternalBufferProperties.self)(vk.physical, &bufferInfo, &buffer)
    #expect(buffer.externalMemoryProperties.compatibleHandleTypes == 0 && buffer.externalMemoryProperties.externalMemoryFeatures == 0)

    var tools: UInt32 = 9
    #expect(vk.fn("vkGetPhysicalDeviceToolProperties", PFN_vkGetPhysicalDeviceToolProperties.self)(vk.physical, &tools, nil) == VK_SUCCESS)
    #expect(tools == 0)
  }

  // MARK: Descriptor set layout support

  @Test func aLayoutIsSupportedWhereTheLayerWouldMakeIt() throws {
    let vk = VK()
    func support(_ bindings: [(UInt32, VkDescriptorType, UInt32)]) -> VkBool32 {
      let b = bindings.map {
        VkDescriptorSetLayoutBinding(binding: $0.0, descriptorType: $0.1, descriptorCount: $0.2, stageFlags: VK_SHADER_STAGE_ALL.rawValue,
                                     pImmutableSamplers: nil)
      }
      var out = VkDescriptorSetLayoutSupport()
      out.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_SUPPORT
      out.supported = 0xFF
      b.withUnsafeBufferPointer { bp in
        var info = VkDescriptorSetLayoutCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO
        info.bindingCount = UInt32(b.count)
        info.pBindings = bp.baseAddress
        vk.fn("vkGetDescriptorSetLayoutSupport", PFN_vkGetDescriptorSetLayoutSupport.self)(vk.device, &info, &out)
      }
      return out.supported
    }
    #expect(support([(0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 2), (1, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, 1)]) == 1)
    // An inline uniform block's count is bytes: a multiple of 4, up to the block limit.
    #expect(support([(0, VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK, 4)]) == 1)
    #expect(support([(0, VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK, 6)]) == 0)
    #expect(support([(0, VK_DESCRIPTOR_TYPE_INLINE_UNIFORM_BLOCK, maxInlineUniformBlockSize + 4)]) == 0)
    // A kind the layer has no word for.
    #expect(support([(0, VkDescriptorType(rawValue: 1_000_150_000), 1)]) == 0)
    // More dynamic buffers than the set's limit.
    #expect(support([(0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC, 9)]) == 0)
    #expect(support([(0, VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC, 8)]) == 1)
    // More samplers than the heap has.
    #expect(support([(0, VK_DESCRIPTOR_TYPE_SAMPLER, vk.gpu.limits.heapSamplers + 1)]) == 0)
  }

  // MARK: Private data

  @Test func privateDataIsAValueForEachObjectAndSlot() throws {
    let vk = VK()
    var info = VkPrivateDataSlotCreateInfo()
    info.sType = VK_STRUCTURE_TYPE_PRIVATE_DATA_SLOT_CREATE_INFO
    var a: VkPrivateDataSlot?
    var b: VkPrivateDataSlot?
    let create = vk.fn("vkCreatePrivateDataSlot", PFN_vkCreatePrivateDataSlot.self)
    #expect(create(vk.device, &info, nil, &a) == VK_SUCCESS)
    #expect(create(vk.device, &info, nil, &b) == VK_SUCCESS)
    let set = vk.fn("vkSetPrivateData", PFN_vkSetPrivateData.self)
    let get = vk.fn("vkGetPrivateData", PFN_vkGetPrivateData.self)
    let handle = UInt64(UInt(bitPattern: vk.queue))
    var value: UInt64 = 99
    get(vk.device, VK_OBJECT_TYPE_QUEUE, handle, a, &value)
    #expect(value == 0)
    #expect(set(vk.device, VK_OBJECT_TYPE_QUEUE, handle, a, 0x1234) == VK_SUCCESS)
    #expect(set(vk.device, VK_OBJECT_TYPE_QUEUE, handle, b, 0x5678) == VK_SUCCESS)
    get(vk.device, VK_OBJECT_TYPE_QUEUE, handle, a, &value)
    #expect(value == 0x1234)
    get(vk.device, VK_OBJECT_TYPE_QUEUE, handle, b, &value)
    #expect(value == 0x5678)
    #expect(set(vk.device, VK_OBJECT_TYPE_QUEUE, handle, a, 7) == VK_SUCCESS)
    get(vk.device, VK_OBJECT_TYPE_QUEUE, handle, a, &value)
    #expect(value == 7)
    // Another object of the same slot has its own.
    get(vk.device, VK_OBJECT_TYPE_DEVICE, handle, a, &value)
    #expect(value == 0)
    vk.fn("vkDestroyPrivateDataSlot", PFN_vkDestroyPrivateDataSlot.self)(vk.device, a, nil)
    vk.fn("vkDestroyPrivateDataSlot", PFN_vkDestroyPrivateDataSlot.self)(vk.device, b, nil)
  }

  // MARK: Properties and features

  /// The words of a structure after its header, filled with `pattern` first, as the CTS does to tell what a command wrote.
  private func words<T>(_ s: T) -> [UInt32] {
    withUnsafeBytes(of: s) { raw in (2..<raw.count / 4).map { raw.load(fromByteOffset: $0 * 4, as: UInt32.self) } }
  }

  @Test func theAggregatePropertiesAreWrittenWholeAndTheirPartsAgree() throws {
    let vk = VK(gpu: FakeGPU(limits: FakeGPU.fullLimits()))
    func query(_ pattern: UInt8) -> (p11: VkPhysicalDeviceVulkan11Properties, p12: VkPhysicalDeviceVulkan12Properties, p13: VkPhysicalDeviceVulkan13Properties, words: [[UInt32]]) {
      var p13 = VkPhysicalDeviceVulkan13Properties()
      var p12 = VkPhysicalDeviceVulkan12Properties()
      var p11 = VkPhysicalDeviceVulkan11Properties()
      withUnsafeMutableBytes(of: &p13) { $0.initializeMemory(as: UInt8.self, repeating: pattern) }
      withUnsafeMutableBytes(of: &p12) { $0.initializeMemory(as: UInt8.self, repeating: pattern) }
      withUnsafeMutableBytes(of: &p11) { $0.initializeMemory(as: UInt8.self, repeating: pattern) }
      p13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_PROPERTIES
      p13.pNext = nil
      p12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_PROPERTIES
      p12.pNext = withUnsafeMutablePointer(to: &p13) { UnsafeMutableRawPointer($0) }
      p11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES
      p11.pNext = withUnsafeMutablePointer(to: &p12) { UnsafeMutableRawPointer($0) }
      var p2 = VkPhysicalDeviceProperties2()
      p2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2
      p2.pNext = withUnsafeMutablePointer(to: &p11) { UnsafeMutableRawPointer($0) }
      vk.fn("vkGetPhysicalDeviceProperties2", PFN_vkGetPhysicalDeviceProperties2.self)(vk.physical, &p2)
      return (p11, p12, p13, [words(p11), words(p12), words(p13)])
    }
    let (a11, a12, _, aw) = query(0xAA)
    let (_, _, _, bw) = query(0x55)
    // Every word written, padding too: the same whatever was there.
    #expect(aw[0] == bw[0], "Vulkan11Properties")
    #expect(aw[1] == bw[1], "Vulkan12Properties")
    #expect(aw[2] == bw[2], "Vulkan13Properties")
    // The parts say what the aggregate does.
    var m3 = VkPhysicalDeviceMaintenance3Properties()
    m3.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MAINTENANCE_3_PROPERTIES
    var driver = VkPhysicalDeviceDriverProperties()
    driver.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES
    var id = VkPhysicalDeviceIDProperties()
    id.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ID_PROPERTIES
    var subgroup = VkPhysicalDeviceSubgroupProperties()
    subgroup.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SUBGROUP_PROPERTIES
    var timeline = VkPhysicalDeviceTimelineSemaphoreProperties()
    timeline.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_PROPERTIES
    var p2 = VkPhysicalDeviceProperties2()
    p2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2
    withUnsafeMutablePointer(to: &m3) { m3p in
      withUnsafeMutablePointer(to: &driver) { dp in
        withUnsafeMutablePointer(to: &id) { ip in
          withUnsafeMutablePointer(to: &subgroup) { sp in
            withUnsafeMutablePointer(to: &timeline) { tp in
              tp.pointee.pNext = nil
              sp.pointee.pNext = UnsafeMutableRawPointer(tp)
              ip.pointee.pNext = UnsafeMutableRawPointer(sp)
              dp.pointee.pNext = UnsafeMutableRawPointer(ip)
              m3p.pointee.pNext = UnsafeMutableRawPointer(dp)
              p2.pNext = UnsafeMutableRawPointer(m3p)
              vk.fn("vkGetPhysicalDeviceProperties2", PFN_vkGetPhysicalDeviceProperties2.self)(vk.physical, &p2)
            }
          }
        }
      }
    }
    #expect(m3.maxPerSetDescriptors == a11.maxPerSetDescriptors && m3.maxPerSetDescriptors >= 1024)
    #expect(m3.maxMemoryAllocationSize == a11.maxMemoryAllocationSize && m3.maxMemoryAllocationSize >= 1 << 30)
    #expect(subgroup.subgroupSize == a11.subgroupSize && subgroup.subgroupSize >= 1)
    #expect(timeline.maxTimelineSemaphoreValueDifference == a12.maxTimelineSemaphoreValueDifference)
    #expect(withUnsafeBytes(of: id.deviceUUID) { Array($0) } == withUnsafeBytes(of: a11.deviceUUID) { Array($0) })
    #expect(withUnsafeBytes(of: id.deviceUUID) { Array($0) } != [UInt8](repeating: 0, count: 16))
    #expect(driver.driverID == a12.driverID)
  }

  @Test func theDriverNamesItselfInTerminatedStrings() throws {
    let vk = VK()
    var driver = VkPhysicalDeviceDriverProperties()
    withUnsafeMutableBytes(of: &driver) { $0.initializeMemory(as: UInt8.self, repeating: 0xAA) }
    driver.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES
    driver.pNext = nil
    var p2 = VkPhysicalDeviceProperties2()
    p2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2
    p2.pNext = withUnsafeMutablePointer(to: &driver) { UnsafeMutableRawPointer($0) }
    vk.fn("vkGetPhysicalDeviceProperties2", PFN_vkGetPhysicalDeviceProperties2.self)(vk.physical, &p2)
    let name = withUnsafeBytes(of: driver.driverName) { Array($0) }
    let info = withUnsafeBytes(of: driver.driverInfo) { Array($0) }
    #expect(name.contains(0) && name[0] != 0)
    #expect(info.contains(0))
    #expect(name.count == Int(VK_MAX_DRIVER_NAME_SIZE) && info.count == Int(VK_MAX_DRIVER_INFO_SIZE))
    // The layer has passed no conformance run and has no registered id.
    #expect(driver.conformanceVersion.major == 0 && driver.conformanceVersion.minor == 0)
  }

  @Test func theAggregateFeaturesAreWrittenWholeAndAgreeWithTheirParts() throws {
    let vk = VK(gpu: FakeGPU(limits: FakeGPU.fullLimits()))
    func query(_ pattern: UInt8) -> (f11: VkPhysicalDeviceVulkan11Features, f12: VkPhysicalDeviceVulkan12Features, f13: VkPhysicalDeviceVulkan13Features, words: [[UInt32]]) {
      var f13 = VkPhysicalDeviceVulkan13Features()
      var f12 = VkPhysicalDeviceVulkan12Features()
      var f11 = VkPhysicalDeviceVulkan11Features()
      withUnsafeMutableBytes(of: &f13) { $0.initializeMemory(as: UInt8.self, repeating: pattern) }
      withUnsafeMutableBytes(of: &f12) { $0.initializeMemory(as: UInt8.self, repeating: pattern) }
      withUnsafeMutableBytes(of: &f11) { $0.initializeMemory(as: UInt8.self, repeating: pattern) }
      f13.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES
      f13.pNext = nil
      f12.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES
      f12.pNext = withUnsafeMutablePointer(to: &f13) { UnsafeMutableRawPointer($0) }
      f11.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES
      f11.pNext = withUnsafeMutablePointer(to: &f12) { UnsafeMutableRawPointer($0) }
      var f2 = VkPhysicalDeviceFeatures2()
      f2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2
      f2.pNext = withUnsafeMutablePointer(to: &f11) { UnsafeMutableRawPointer($0) }
      vk.fn("vkGetPhysicalDeviceFeatures2", PFN_vkGetPhysicalDeviceFeatures2.self)(vk.physical, &f2)
      return (f11, f12, f13, [words(f11), words(f12), words(f13)])
    }
    let (a11, a12, a13, aw) = query(0xAA)
    let (_, _, _, bw) = query(0x55)
    #expect(aw == bw)
    // The structures promoted into 1.1 to 1.3 say the same, queried one by one.
    var storage16 = VkPhysicalDevice16BitStorageFeatures()
    withUnsafeMutableBytes(of: &storage16) { $0.initializeMemory(as: UInt8.self, repeating: 0xAA) }
    storage16.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_16BIT_STORAGE_FEATURES
    storage16.pNext = nil
    var privateData = VkPhysicalDevicePrivateDataFeatures()
    privateData.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRIVATE_DATA_FEATURES
    privateData.privateData = 0xAA
    var hostReset = VkPhysicalDeviceHostQueryResetFeatures()
    hostReset.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_HOST_QUERY_RESET_FEATURES
    var f2 = VkPhysicalDeviceFeatures2()
    f2.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2
    withUnsafeMutablePointer(to: &hostReset) { hp in
      withUnsafeMutablePointer(to: &privateData) { pp in
        withUnsafeMutablePointer(to: &storage16) { sp in
          pp.pointee.pNext = UnsafeMutableRawPointer(hp)
          sp.pointee.pNext = UnsafeMutableRawPointer(pp)
          f2.pNext = UnsafeMutableRawPointer(sp)
          vk.fn("vkGetPhysicalDeviceFeatures2", PFN_vkGetPhysicalDeviceFeatures2.self)(vk.physical, &f2)
        }
      }
    }
    #expect(storage16.storageBuffer16BitAccess == a11.storageBuffer16BitAccess)
    #expect(storage16.uniformAndStorageBuffer16BitAccess == a11.uniformAndStorageBuffer16BitAccess)
    #expect(storage16.storagePushConstant16 == a11.storagePushConstant16 && storage16.storageInputOutput16 == a11.storageInputOutput16)
    #expect(privateData.privateData == a13.privateData && privateData.privateData == 1)
    #expect(hostReset.hostQueryReset == a12.hostQueryReset && hostReset.hostQueryReset == 1)
  }

  @Test func aDeviceMayBeAskedForTheFeaturesItHas() throws {
    let vk = VK()
    var privateData = VkPhysicalDevicePrivateDataFeatures()
    privateData.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRIVATE_DATA_FEATURES
    privateData.privateData = 1
    var protected = VkPhysicalDeviceProtectedMemoryFeatures()
    protected.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROTECTED_MEMORY_FEATURES
    protected.protectedMemory = 1
    func create(_ chain: UnsafeMutableRawPointer) -> VkResult {
      var priority: Float = 1
      var q = VkDeviceQueueCreateInfo()
      q.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO
      q.queueCount = 1
      var made: VkDevice?
      var r = VK_SUCCESS
      withUnsafePointer(to: &priority) { p in
        q.pQueuePriorities = p
        withUnsafePointer(to: &q) { qp in
          var info = VkDeviceCreateInfo()
          info.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO
          info.pNext = UnsafeRawPointer(chain)
          info.queueCreateInfoCount = 1
          info.pQueueCreateInfos = qp
          r = vk.fn("vkCreateDevice", PFN_vkCreateDevice.self)(vk.physical, &info, nil, &made)
        }
      }
      if made != nil { vk.fn("vkDestroyDevice", PFN_vkDestroyDevice.self)(made, nil) }
      return r
    }
    #expect(withUnsafeMutablePointer(to: &privateData) { create(UnsafeMutableRawPointer($0)) } == VK_SUCCESS)
    #expect(withUnsafeMutablePointer(to: &protected) { create(UnsafeMutableRawPointer($0)) } == VK_ERROR_FEATURE_NOT_PRESENT)
  }

  @Test func theQueueHasTwoDiscretePriorities() throws {
    let vk = VK()
    var p = VkPhysicalDeviceProperties()
    vk.fn("vkGetPhysicalDeviceProperties", PFN_vkGetPhysicalDeviceProperties.self)(vk.physical, &p)
    #expect(p.limits.discreteQueuePriorities >= 2)
  }

  // MARK: Memory requirements

  @Test func aRequirementsChainGetsItsDedicatedAnswerAndTheDeviceQueryAgrees() throws {
    let vk = VK()
    let memory = vk.allocate(MemoryTypes.upload, 4096)
    let usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT.rawValue
    let buffer = vk.buffer(300, usage: usage, in: memory, at: 0)
    var info = VkBufferMemoryRequirementsInfo2()
    info.sType = VK_STRUCTURE_TYPE_BUFFER_MEMORY_REQUIREMENTS_INFO_2
    info.buffer = buffer
    var dedicated = VkMemoryDedicatedRequirements()
    dedicated.sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_REQUIREMENTS
    dedicated.prefersDedicatedAllocation = 0xAA
    dedicated.requiresDedicatedAllocation = 0xAA
    var req = VkMemoryRequirements2()
    req.sType = VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2
    req.pNext = withUnsafeMutablePointer(to: &dedicated) { UnsafeMutableRawPointer($0) }
    vk.fn("vkGetBufferMemoryRequirements2", PFN_vkGetBufferMemoryRequirements2.self)(vk.device, &info, &req)
    #expect(dedicated.prefersDedicatedAllocation == 0 && dedicated.requiresDedicatedAllocation == 0)

    // Without making the buffer (maintenance4's query): the same requirements.
    var create = VkBufferCreateInfo()
    create.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO
    create.size = 300
    create.usage = usage
    var device = VkDeviceBufferMemoryRequirements()
    device.sType = VK_STRUCTURE_TYPE_DEVICE_BUFFER_MEMORY_REQUIREMENTS
    var other = VkMemoryRequirements2()
    other.sType = VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2
    withUnsafePointer(to: &create) { c in
      device.pCreateInfo = c
      vk.fn("vkGetDeviceBufferMemoryRequirements", PFN_vkGetDeviceBufferMemoryRequirements.self)(vk.device, &device, &other)
    }
    #expect(other.memoryRequirements.size == req.memoryRequirements.size)
    #expect(other.memoryRequirements.alignment == req.memoryRequirements.alignment)
    #expect(other.memoryRequirements.memoryTypeBits == req.memoryRequirements.memoryTypeBits)
  }

  @Test func aBufferPastTheHeapIsOutOfMemoryAndNeverATrap() throws {
    let vk = VK()
    var info = VkBufferCreateInfo()
    info.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO
    info.usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT.rawValue
    var b: VkBuffer?
    for size in [UInt64.max, UInt64.max - 62, maxBufferSize + 1] {
      info.size = size
      #expect(vk.fn("vkCreateBuffer", PFN_vkCreateBuffer.self)(vk.device, &info, nil, &b) == VK_ERROR_OUT_OF_DEVICE_MEMORY)
    }
    info.size = maxBufferSize
    #expect(vk.fn("vkCreateBuffer", PFN_vkCreateBuffer.self)(vk.device, &info, nil, &b) == VK_SUCCESS)
    var req = VkMemoryRequirements()
    vk.fn("vkGetBufferMemoryRequirements", PFN_vkGetBufferMemoryRequirements.self)(vk.device, b, &req)
    #expect(req.size >= maxBufferSize)
  }

  // MARK: Descriptor update templates

  @Test func aTemplateUpdatesASetAsTheWritesDo() throws {
    let vk = VK()
    let memory = vk.allocate(MemoryTypes.upload, 4096)
    let usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT.rawValue | VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT.rawValue
    let buffers = [vk.buffer(256, usage: usage, in: memory, at: 0), vk.buffer(256, usage: usage, in: memory, at: 1024)]
    let layout = vk.setLayout([(0, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 2)])
    let pool = vk.descriptorPool(sets: 2, sizes: [(VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 4)])
    let (_, direct) = vk.allocateSet(pool, layout)
    let (_, templated) = vk.allocateSet(pool, layout)
    let infos = [VkDescriptorBufferInfo(buffer: buffers[0], offset: 0, range: 256), VkDescriptorBufferInfo(buffer: buffers[1], offset: 16, range: 128)]
    vk.writeBuffers(direct, binding: 0, type: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, infos)

    var entry = VkDescriptorUpdateTemplateEntry(
      dstBinding: 0, dstArrayElement: 0, descriptorCount: 2, descriptorType: VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, offset: 0,
      stride: MemoryLayout<VkDescriptorBufferInfo>.stride)
    var info = VkDescriptorUpdateTemplateCreateInfo()
    info.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_UPDATE_TEMPLATE_CREATE_INFO
    info.descriptorUpdateEntryCount = 1
    info.templateType = VK_DESCRIPTOR_UPDATE_TEMPLATE_TYPE_DESCRIPTOR_SET
    info.descriptorSetLayout = layout
    var template: VkDescriptorUpdateTemplate?
    withUnsafePointer(to: &entry) { e in
      info.pDescriptorUpdateEntries = e
      #expect(vk.fn("vkCreateDescriptorUpdateTemplate", PFN_vkCreateDescriptorUpdateTemplate.self)(vk.device, &info, nil, &template) == VK_SUCCESS)
    }
    infos.withUnsafeBytes { data in
      vk.fn("vkUpdateDescriptorSetWithTemplate", PFN_vkUpdateDescriptorSetWithTemplate.self)(vk.device, templated, template, data.baseAddress)
    }
    let a = Handle.get(direct, DescriptorSetObject.self)!
    let b = Handle.get(templated, DescriptorSetObject.self)!
    #expect(a.bytes == b.bytes)
    #expect(vk.gpu.bytes(a.address, count: a.bytes) == vk.gpu.bytes(b.address, count: b.bytes))
    #expect(vk.gpu.bytes(a.address, count: a.bytes).contains { $0 != 0 })
    vk.fn("vkDestroyDescriptorUpdateTemplate", PFN_vkDestroyDescriptorUpdateTemplate.self)(vk.device, template, nil)
  }
}
