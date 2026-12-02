// SPDX-License-Identifier: BSD-3-Clause

// The commands of the extensions the layer advertises that its features leave unused: an extension's every command resolves
// once the device is made with it, whether or not the feature that uses it is on. The layer's features for each of these are
// clear, so a call is one the application may not make; each says so by recording a failure (a command) or returning
// VK_ERROR_FEATURE_NOT_PRESENT (a query), and the one device group query that has an answer gives it.

import GPUCore
import TDVulkan

// MARK: VK_EXT_descriptor_buffer: embedded samplers and capture and replay

/// No set layout has embedded immutable samplers (descriptorBufferCaptureReplay and the layout flag are clear).
func core_vkCmdBindDescriptorBufferEmbeddedSamplersEXT(_ commandBuffer: VkCommandBuffer?, _ pipelineBindPoint: VkPipelineBindPoint,
                                                      _ layout: VkPipelineLayout?, _ set: UInt32)
{
  guard let b = unsafe Handle.get(commandBuffer, CommandBufferObject.self) else { return }
  b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "embedded immutable samplers")
}

func core_vkGetBufferOpaqueCaptureDescriptorDataEXT(_ device: VkDevice?, _ pInfo: UnsafePointer<VkBufferCaptureDescriptorDataInfoEXT>?,
                                                    _ pData: UnsafeMutableRawPointer?) -> VkResult
{
  say("unsupported: descriptor capture and replay")
  return VK_ERROR_FEATURE_NOT_PRESENT
}

func core_vkGetImageOpaqueCaptureDescriptorDataEXT(_ device: VkDevice?, _ pInfo: UnsafePointer<VkImageCaptureDescriptorDataInfoEXT>?,
                                                   _ pData: UnsafeMutableRawPointer?) -> VkResult
{
  say("unsupported: descriptor capture and replay")
  return VK_ERROR_FEATURE_NOT_PRESENT
}

func core_vkGetImageViewOpaqueCaptureDescriptorDataEXT(_ device: VkDevice?,
                                                       _ pInfo: UnsafePointer<VkImageViewCaptureDescriptorDataInfoEXT>?,
                                                       _ pData: UnsafeMutableRawPointer?) -> VkResult
{
  say("unsupported: descriptor capture and replay")
  return VK_ERROR_FEATURE_NOT_PRESENT
}

func core_vkGetSamplerOpaqueCaptureDescriptorDataEXT(_ device: VkDevice?, _ pInfo: UnsafePointer<VkSamplerCaptureDescriptorDataInfoEXT>?,
                                                     _ pData: UnsafeMutableRawPointer?) -> VkResult
{
  say("unsupported: descriptor capture and replay")
  return VK_ERROR_FEATURE_NOT_PRESENT
}

// MARK: VK_EXT_extended_dynamic_state3: the state the layer's pipelines don't leave dynamic

func core_vkCmdSetRasterizationSamplesEXT(_ commandBuffer: VkCommandBuffer?, _ rasterizationSamples: VkSampleCountFlagBits) {
  guard let b = unsafe Handle.get(commandBuffer, CommandBufferObject.self) else { return }
  b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "a dynamic rasterization sample count")
}

func core_vkCmdSetAlphaToOneEnableEXT(_ commandBuffer: VkCommandBuffer?, _ alphaToOneEnable: VkBool32) {
  guard let b = unsafe Handle.get(commandBuffer, CommandBufferObject.self) else { return }
  if alphaToOneEnable != 0 { b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "alpha to one") }
}

func core_vkCmdSetTessellationDomainOriginEXT(_ commandBuffer: VkCommandBuffer?, _ domainOrigin: VkTessellationDomainOrigin) {
  guard let b = unsafe Handle.get(commandBuffer, CommandBufferObject.self) else { return }
  b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "a dynamic tessellation domain origin")
}

// MARK: VK_KHR_swapchain: device groups

/// One device in the group, and it presents its own images.
func core_vkGetDeviceGroupPresentCapabilitiesKHR(_ device: VkDevice?,
                                                 _ pDeviceGroupPresentCapabilities: UnsafeMutablePointer<VkDeviceGroupPresentCapabilitiesKHR>?) -> VkResult
{
  guard let c = unsafe pDeviceGroupPresentCapabilities else { return VK_ERROR_INITIALIZATION_FAILED }
  unsafe withUnsafeMutableBytes(of: &c.pointee.presentMask) { raw in
    unsafe raw.initializeMemory(as: UInt8.self, repeating: 0)
    unsafe raw.storeBytes(of: UInt32(1), toByteOffset: 0, as: UInt32.self)
  }
  unsafe c.pointee.modes = VK_DEVICE_GROUP_PRESENT_MODE_LOCAL_BIT_KHR.rawValue
  return VK_SUCCESS
}

func core_vkGetDeviceGroupSurfacePresentModesKHR(_ device: VkDevice?, _ surface: VkSurfaceKHR?,
                                                 _ pModes: UnsafeMutablePointer<VkDeviceGroupPresentModeFlagsKHR>?) -> VkResult
{
  guard let m = unsafe pModes else { return VK_ERROR_INITIALIZATION_FAILED }
  unsafe m.pointee = VK_DEVICE_GROUP_PRESENT_MODE_LOCAL_BIT_KHR.rawValue
  return VK_SUCCESS
}
