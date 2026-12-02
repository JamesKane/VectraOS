// SPDX-License-Identifier: BSD-3-Clause

// The layer's own vkGetDeviceProcAddr and the commands of the extensions it lists.

import GPUCore
import Testing
import TDVulkan
@testable import VulkanCoreDriver

private func instanceProc(_ vk: VK, _ name: String) -> UnsafeRawPointer? { name.withCString { coreGetInstanceProcAddr(vk.instance, $0) } }
private func deviceProc(_ device: VkDevice?, _ name: String) -> UnsafeRawPointer? { name.withCString { coreGetDeviceProcAddr(device, $0) } }

extension VulkanCoreDriverTests {
  @Test func vkGetDeviceProcAddrGivesADeviceItsOwnCommandsAndOfAnExtensionOnlyThoseItWasMadeWith() throws {
    let vk = VK()
    guard let gdpa = unsafe instanceProc(vk, "vkGetDeviceProcAddr") else {
      Issue.record("no vkGetDeviceProcAddr")
      return
    }
    let get = unsafe unsafeBitCast(gdpa, to: PFN_vkGetDeviceProcAddr.self)
    func has(_ name: String) -> Bool { name.withCString { unsafe get(vk.device, $0) != nil } }
    #expect(has("vkCmdDraw") && has("vkGetDeviceProcAddr"))
    // An instance command is none of a device's.
    #expect(!has("vkGetPhysicalDeviceFeatures") && !has("vkCreateDevice") && !has("vkDestroyInstance"))
    // The commands of the extensions the layer lists, which a device made with none doesn't have.
    for n in [
      "vkCreateSwapchainKHR", "vkGetDeviceGroupPresentCapabilitiesKHR", "vkCmdBindDescriptorBuffersEXT",
      "vkCmdBindDescriptorBufferEmbeddedSamplersEXT", "vkGetBufferOpaqueCaptureDescriptorDataEXT", "vkCmdSetCullModeEXT",
      "vkCmdSetRasterizationSamplesEXT", "vkCmdSetAlphaToOneEnableEXT", "vkCmdSetTessellationDomainOriginEXT",
      "vkCreatePrivateDataSlotEXT", "vkSetPrivateDataEXT", "vkGetPrivateDataEXT", "vkDestroyPrivateDataSlotEXT",
    ] {
      #expect(!has(n), "\(n) of a device made with no extension")
      #expect(instanceProc(vk, n) != nil, "\(n) is the layer's")
    }
  }

  @Test func theExtensionsTheLayerListsHaveEveryCommandTheirSpecificationsName() throws {
    let vk = VK()
    let list = ["VK_KHR_swapchain", "VK_EXT_descriptor_buffer", "VK_EXT_private_data"]
    var made: VkDevice?
    var priority: Float = 1
    var q = VkDeviceQueueCreateInfo()
    q.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO
    q.queueCount = 1
    // The names live as long as the call: C strings made once and left.
    var names: [UnsafePointer<CChar>?] = []
    for n in list {
      let c = Array(n.utf8CString)
      let p = UnsafeMutablePointer<CChar>.allocate(capacity: c.count)
      p.initialize(from: c, count: c.count)
      names.append(UnsafePointer(p))
    }
    withUnsafePointer(to: &priority) { pp in
      q.pQueuePriorities = pp
      names.withUnsafeBufferPointer { e in
        var info = VkDeviceCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO
        info.queueCreateInfoCount = 1
        info.enabledExtensionCount = UInt32(list.count)
        info.ppEnabledExtensionNames = e.baseAddress
        withUnsafePointer(to: &q) { qp in
          info.pQueueCreateInfos = qp
          #expect(vk.fn("vkCreateDevice", PFN_vkCreateDevice.self)(vk.physical, &info, nil, &made) == VK_SUCCESS)
        }
      }
    }
    for n in [
      "vkCreateSwapchainKHR", "vkDestroySwapchainKHR", "vkGetSwapchainImagesKHR", "vkAcquireNextImageKHR", "vkQueuePresentKHR",
      "vkGetDeviceGroupPresentCapabilitiesKHR", "vkGetDeviceGroupSurfacePresentModesKHR", "vkAcquireNextImage2KHR",
      "vkGetDescriptorSetLayoutSizeEXT", "vkGetDescriptorSetLayoutBindingOffsetEXT", "vkGetDescriptorEXT",
      "vkCmdBindDescriptorBuffersEXT", "vkCmdSetDescriptorBufferOffsetsEXT", "vkCmdBindDescriptorBufferEmbeddedSamplersEXT",
      "vkGetBufferOpaqueCaptureDescriptorDataEXT", "vkGetImageOpaqueCaptureDescriptorDataEXT",
      "vkGetImageViewOpaqueCaptureDescriptorDataEXT", "vkGetSamplerOpaqueCaptureDescriptorDataEXT",
      "vkCreatePrivateDataSlotEXT", "vkDestroyPrivateDataSlotEXT", "vkSetPrivateDataEXT", "vkGetPrivateDataEXT",
    ] {
      #expect(deviceProc(made, n) != nil, "\(n) of a device made with its extension")
    }
    vk.fn("vkDestroyDevice", PFN_vkDestroyDevice.self)(made, nil)
  }
}
