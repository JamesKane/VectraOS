// SPDX-License-Identifier: BSD-3-Clause

// The layer's entry points, by name, and the vkGetInstanceProcAddr and vkGetDeviceProcAddr the loader calls
// (D121): an instance gives out every command and a device only its own (and an extension's only if it was made with it).

import TDVulkan

/// Every command the layer implements, by name.
let coreEntries: [(name: StaticString, function: PFN_vkVoidFunction)] = [
  ("vkAcquireNextImage2KHR", unsafe unsafeBitCast(core_vkAcquireNextImage2KHR as PFN_vkAcquireNextImage2KHR, to: PFN_vkVoidFunction.self)),
  ("vkAcquireNextImageKHR", unsafe unsafeBitCast(core_vkAcquireNextImageKHR as PFN_vkAcquireNextImageKHR, to: PFN_vkVoidFunction.self)),
  ("vkAllocateCommandBuffers", unsafe unsafeBitCast(core_vkAllocateCommandBuffers as PFN_vkAllocateCommandBuffers, to: PFN_vkVoidFunction.self)),
  ("vkAllocateDescriptorSets", unsafe unsafeBitCast(core_vkAllocateDescriptorSets as PFN_vkAllocateDescriptorSets, to: PFN_vkVoidFunction.self)),
  ("vkAllocateMemory", unsafe unsafeBitCast(core_vkAllocateMemory as PFN_vkAllocateMemory, to: PFN_vkVoidFunction.self)),
  ("vkBeginCommandBuffer", unsafe unsafeBitCast(core_vkBeginCommandBuffer as PFN_vkBeginCommandBuffer, to: PFN_vkVoidFunction.self)),
  ("vkBindBufferMemory", unsafe unsafeBitCast(core_vkBindBufferMemory as PFN_vkBindBufferMemory, to: PFN_vkVoidFunction.self)),
  ("vkBindBufferMemory2", unsafe unsafeBitCast(core_vkBindBufferMemory2 as PFN_vkBindBufferMemory2, to: PFN_vkVoidFunction.self)),
  ("vkBindImageMemory", unsafe unsafeBitCast(core_vkBindImageMemory as PFN_vkBindImageMemory, to: PFN_vkVoidFunction.self)),
  ("vkBindImageMemory2", unsafe unsafeBitCast(core_vkBindImageMemory2 as PFN_vkBindImageMemory2, to: PFN_vkVoidFunction.self)),
  ("vkCmdBeginQuery", unsafe unsafeBitCast(core_vkCmdBeginQuery as PFN_vkCmdBeginQuery, to: PFN_vkVoidFunction.self)),
  ("vkCmdBeginRendering", unsafe unsafeBitCast(core_vkCmdBeginRendering as PFN_vkCmdBeginRendering, to: PFN_vkVoidFunction.self)),
  ("vkCmdBeginRenderPass", unsafe unsafeBitCast(core_vkCmdBeginRenderPass as PFN_vkCmdBeginRenderPass, to: PFN_vkVoidFunction.self)),
  ("vkCmdBeginRenderPass2", unsafe unsafeBitCast(core_vkCmdBeginRenderPass2 as PFN_vkCmdBeginRenderPass2, to: PFN_vkVoidFunction.self)),
  ("vkCmdBindDescriptorBuffersEXT", unsafe unsafeBitCast(core_vkCmdBindDescriptorBuffersEXT as PFN_vkCmdBindDescriptorBuffersEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdBindDescriptorSets", unsafe unsafeBitCast(core_vkCmdBindDescriptorSets as PFN_vkCmdBindDescriptorSets, to: PFN_vkVoidFunction.self)),
  ("vkCmdBindIndexBuffer", unsafe unsafeBitCast(core_vkCmdBindIndexBuffer as PFN_vkCmdBindIndexBuffer, to: PFN_vkVoidFunction.self)),
  ("vkCmdBindPipeline", unsafe unsafeBitCast(core_vkCmdBindPipeline as PFN_vkCmdBindPipeline, to: PFN_vkVoidFunction.self)),
  ("vkCmdBindVertexBuffers", unsafe unsafeBitCast(core_vkCmdBindVertexBuffers as PFN_vkCmdBindVertexBuffers, to: PFN_vkVoidFunction.self)),
  ("vkCmdBlitImage", unsafe unsafeBitCast(core_vkCmdBlitImage as PFN_vkCmdBlitImage, to: PFN_vkVoidFunction.self)),
  ("vkCmdBlitImage2", unsafe unsafeBitCast(core_vkCmdBlitImage2 as PFN_vkCmdBlitImage2, to: PFN_vkVoidFunction.self)),
  ("vkCmdClearAttachments", unsafe unsafeBitCast(core_vkCmdClearAttachments as PFN_vkCmdClearAttachments, to: PFN_vkVoidFunction.self)),
  ("vkCmdClearColorImage", unsafe unsafeBitCast(core_vkCmdClearColorImage as PFN_vkCmdClearColorImage, to: PFN_vkVoidFunction.self)),
  ("vkCmdClearDepthStencilImage", unsafe unsafeBitCast(core_vkCmdClearDepthStencilImage as PFN_vkCmdClearDepthStencilImage, to: PFN_vkVoidFunction.self)),
  ("vkCmdCopyBuffer", unsafe unsafeBitCast(core_vkCmdCopyBuffer as PFN_vkCmdCopyBuffer, to: PFN_vkVoidFunction.self)),
  ("vkCmdCopyBuffer2", unsafe unsafeBitCast(core_vkCmdCopyBuffer2 as PFN_vkCmdCopyBuffer2, to: PFN_vkVoidFunction.self)),
  ("vkCmdCopyBufferToImage", unsafe unsafeBitCast(core_vkCmdCopyBufferToImage as PFN_vkCmdCopyBufferToImage, to: PFN_vkVoidFunction.self)),
  ("vkCmdCopyBufferToImage2", unsafe unsafeBitCast(core_vkCmdCopyBufferToImage2 as PFN_vkCmdCopyBufferToImage2, to: PFN_vkVoidFunction.self)),
  ("vkCmdCopyImage", unsafe unsafeBitCast(core_vkCmdCopyImage as PFN_vkCmdCopyImage, to: PFN_vkVoidFunction.self)),
  ("vkCmdCopyImage2", unsafe unsafeBitCast(core_vkCmdCopyImage2 as PFN_vkCmdCopyImage2, to: PFN_vkVoidFunction.self)),
  ("vkCmdCopyImageToBuffer", unsafe unsafeBitCast(core_vkCmdCopyImageToBuffer as PFN_vkCmdCopyImageToBuffer, to: PFN_vkVoidFunction.self)),
  ("vkCmdCopyImageToBuffer2", unsafe unsafeBitCast(core_vkCmdCopyImageToBuffer2 as PFN_vkCmdCopyImageToBuffer2, to: PFN_vkVoidFunction.self)),
  ("vkCmdDispatch", unsafe unsafeBitCast(core_vkCmdDispatch as PFN_vkCmdDispatch, to: PFN_vkVoidFunction.self)),
  ("vkCmdDispatchIndirect", unsafe unsafeBitCast(core_vkCmdDispatchIndirect as PFN_vkCmdDispatchIndirect, to: PFN_vkVoidFunction.self)),
  ("vkCmdDraw", unsafe unsafeBitCast(core_vkCmdDraw as PFN_vkCmdDraw, to: PFN_vkVoidFunction.self)),
  ("vkCmdDrawIndexed", unsafe unsafeBitCast(core_vkCmdDrawIndexed as PFN_vkCmdDrawIndexed, to: PFN_vkVoidFunction.self)),
  ("vkCmdDrawIndexedIndirect", unsafe unsafeBitCast(core_vkCmdDrawIndexedIndirect as PFN_vkCmdDrawIndexedIndirect, to: PFN_vkVoidFunction.self)),
  ("vkCmdDrawIndexedIndirectCount", unsafe unsafeBitCast(core_vkCmdDrawIndexedIndirectCount as PFN_vkCmdDrawIndexedIndirectCount, to: PFN_vkVoidFunction.self)),
  ("vkCmdDrawIndirect", unsafe unsafeBitCast(core_vkCmdDrawIndirect as PFN_vkCmdDrawIndirect, to: PFN_vkVoidFunction.self)),
  ("vkCmdDrawIndirectCount", unsafe unsafeBitCast(core_vkCmdDrawIndirectCount as PFN_vkCmdDrawIndirectCount, to: PFN_vkVoidFunction.self)),
  ("vkCmdEndQuery", unsafe unsafeBitCast(core_vkCmdEndQuery as PFN_vkCmdEndQuery, to: PFN_vkVoidFunction.self)),
  ("vkCmdEndRendering", unsafe unsafeBitCast(core_vkCmdEndRendering as PFN_vkCmdEndRendering, to: PFN_vkVoidFunction.self)),
  ("vkCmdEndRenderPass", unsafe unsafeBitCast(core_vkCmdEndRenderPass as PFN_vkCmdEndRenderPass, to: PFN_vkVoidFunction.self)),
  ("vkCmdEndRenderPass2", unsafe unsafeBitCast(core_vkCmdEndRenderPass2 as PFN_vkCmdEndRenderPass2, to: PFN_vkVoidFunction.self)),
  ("vkCmdExecuteCommands", unsafe unsafeBitCast(core_vkCmdExecuteCommands as PFN_vkCmdExecuteCommands, to: PFN_vkVoidFunction.self)),
  ("vkCmdFillBuffer", unsafe unsafeBitCast(core_vkCmdFillBuffer as PFN_vkCmdFillBuffer, to: PFN_vkVoidFunction.self)),
  ("vkCmdNextSubpass", unsafe unsafeBitCast(core_vkCmdNextSubpass as PFN_vkCmdNextSubpass, to: PFN_vkVoidFunction.self)),
  ("vkCmdNextSubpass2", unsafe unsafeBitCast(core_vkCmdNextSubpass2 as PFN_vkCmdNextSubpass2, to: PFN_vkVoidFunction.self)),
  ("vkCmdPipelineBarrier", unsafe unsafeBitCast(core_vkCmdPipelineBarrier as PFN_vkCmdPipelineBarrier, to: PFN_vkVoidFunction.self)),
  ("vkCmdPipelineBarrier2", unsafe unsafeBitCast(core_vkCmdPipelineBarrier2 as PFN_vkCmdPipelineBarrier2, to: PFN_vkVoidFunction.self)),
  ("vkCmdPushConstants", unsafe unsafeBitCast(core_vkCmdPushConstants as PFN_vkCmdPushConstants, to: PFN_vkVoidFunction.self)),
  ("vkCmdResetEvent", unsafe unsafeBitCast(core_vkCmdResetEvent as PFN_vkCmdResetEvent, to: PFN_vkVoidFunction.self)),
  ("vkCmdResetEvent2", unsafe unsafeBitCast(core_vkCmdResetEvent2 as PFN_vkCmdResetEvent2, to: PFN_vkVoidFunction.self)),
  ("vkCmdResetQueryPool", unsafe unsafeBitCast(core_vkCmdResetQueryPool as PFN_vkCmdResetQueryPool, to: PFN_vkVoidFunction.self)),
  ("vkCmdResolveImage", unsafe unsafeBitCast(core_vkCmdResolveImage as PFN_vkCmdResolveImage, to: PFN_vkVoidFunction.self)),
  ("vkCmdResolveImage2", unsafe unsafeBitCast(core_vkCmdResolveImage2 as PFN_vkCmdResolveImage2, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetBlendConstants", unsafe unsafeBitCast(core_vkCmdSetBlendConstants as PFN_vkCmdSetBlendConstants, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthBias", unsafe unsafeBitCast(core_vkCmdSetDepthBias as PFN_vkCmdSetDepthBias, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthBounds", unsafe unsafeBitCast(core_vkCmdSetDepthBounds as PFN_vkCmdSetDepthBounds, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDescriptorBufferOffsetsEXT", unsafe unsafeBitCast(core_vkCmdSetDescriptorBufferOffsetsEXT as PFN_vkCmdSetDescriptorBufferOffsetsEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetEvent", unsafe unsafeBitCast(core_vkCmdSetEvent as PFN_vkCmdSetEvent, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetEvent2", unsafe unsafeBitCast(core_vkCmdSetEvent2 as PFN_vkCmdSetEvent2, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetLineWidth", unsafe unsafeBitCast(core_vkCmdSetLineWidth as PFN_vkCmdSetLineWidth, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetScissor", unsafe unsafeBitCast(core_vkCmdSetScissor as PFN_vkCmdSetScissor, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetStencilCompareMask", unsafe unsafeBitCast(core_vkCmdSetStencilCompareMask as PFN_vkCmdSetStencilCompareMask, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetStencilReference", unsafe unsafeBitCast(core_vkCmdSetStencilReference as PFN_vkCmdSetStencilReference, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetStencilWriteMask", unsafe unsafeBitCast(core_vkCmdSetStencilWriteMask as PFN_vkCmdSetStencilWriteMask, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetViewport", unsafe unsafeBitCast(core_vkCmdSetViewport as PFN_vkCmdSetViewport, to: PFN_vkVoidFunction.self)),
  ("vkCmdUpdateBuffer", unsafe unsafeBitCast(core_vkCmdUpdateBuffer as PFN_vkCmdUpdateBuffer, to: PFN_vkVoidFunction.self)),
  ("vkCmdWaitEvents", unsafe unsafeBitCast(core_vkCmdWaitEvents as PFN_vkCmdWaitEvents, to: PFN_vkVoidFunction.self)),
  ("vkCmdWaitEvents2", unsafe unsafeBitCast(core_vkCmdWaitEvents2 as PFN_vkCmdWaitEvents2, to: PFN_vkVoidFunction.self)),
  ("vkCmdWriteTimestamp", unsafe unsafeBitCast(core_vkCmdWriteTimestamp as PFN_vkCmdWriteTimestamp, to: PFN_vkVoidFunction.self)),
  ("vkCmdWriteTimestamp2", unsafe unsafeBitCast(core_vkCmdWriteTimestamp2 as PFN_vkCmdWriteTimestamp2, to: PFN_vkVoidFunction.self)),
  ("vkCreateBuffer", unsafe unsafeBitCast(core_vkCreateBuffer as PFN_vkCreateBuffer, to: PFN_vkVoidFunction.self)),
  ("vkCreateBufferView", unsafe unsafeBitCast(core_vkCreateBufferView as PFN_vkCreateBufferView, to: PFN_vkVoidFunction.self)),
  ("vkCreateCommandPool", unsafe unsafeBitCast(core_vkCreateCommandPool as PFN_vkCreateCommandPool, to: PFN_vkVoidFunction.self)),
  ("vkCreateComputePipelines", unsafe unsafeBitCast(core_vkCreateComputePipelines as PFN_vkCreateComputePipelines, to: PFN_vkVoidFunction.self)),
  ("vkCreateDescriptorPool", unsafe unsafeBitCast(core_vkCreateDescriptorPool as PFN_vkCreateDescriptorPool, to: PFN_vkVoidFunction.self)),
  ("vkCreateDescriptorSetLayout", unsafe unsafeBitCast(core_vkCreateDescriptorSetLayout as PFN_vkCreateDescriptorSetLayout, to: PFN_vkVoidFunction.self)),
  ("vkCreateDevice", unsafe unsafeBitCast(core_vkCreateDevice as PFN_vkCreateDevice, to: PFN_vkVoidFunction.self)),
  ("vkCreateEvent", unsafe unsafeBitCast(core_vkCreateEvent as PFN_vkCreateEvent, to: PFN_vkVoidFunction.self)),
  ("vkCreateFence", unsafe unsafeBitCast(core_vkCreateFence as PFN_vkCreateFence, to: PFN_vkVoidFunction.self)),
  ("vkCreateFramebuffer", unsafe unsafeBitCast(core_vkCreateFramebuffer as PFN_vkCreateFramebuffer, to: PFN_vkVoidFunction.self)),
  ("vkCreateGraphicsPipelines", unsafe unsafeBitCast(core_vkCreateGraphicsPipelines as PFN_vkCreateGraphicsPipelines, to: PFN_vkVoidFunction.self)),
  ("vkCreateHeadlessSurfaceEXT", unsafe unsafeBitCast(core_vkCreateHeadlessSurfaceEXT as PFN_vkCreateHeadlessSurfaceEXT, to: PFN_vkVoidFunction.self)),
  ("vkCreateImage", unsafe unsafeBitCast(core_vkCreateImage as PFN_vkCreateImage, to: PFN_vkVoidFunction.self)),
  ("vkCreateImageView", unsafe unsafeBitCast(core_vkCreateImageView as PFN_vkCreateImageView, to: PFN_vkVoidFunction.self)),
  ("vkCreateInstance", unsafe unsafeBitCast(core_vkCreateInstance as PFN_vkCreateInstance, to: PFN_vkVoidFunction.self)),
  ("vkCreatePipelineCache", unsafe unsafeBitCast(core_vkCreatePipelineCache as PFN_vkCreatePipelineCache, to: PFN_vkVoidFunction.self)),
  ("vkCreatePipelineLayout", unsafe unsafeBitCast(core_vkCreatePipelineLayout as PFN_vkCreatePipelineLayout, to: PFN_vkVoidFunction.self)),
  ("vkCreateQueryPool", unsafe unsafeBitCast(core_vkCreateQueryPool as PFN_vkCreateQueryPool, to: PFN_vkVoidFunction.self)),
  ("vkCreateRenderPass", unsafe unsafeBitCast(core_vkCreateRenderPass as PFN_vkCreateRenderPass, to: PFN_vkVoidFunction.self)),
  ("vkCreateRenderPass2", unsafe unsafeBitCast(core_vkCreateRenderPass2 as PFN_vkCreateRenderPass2, to: PFN_vkVoidFunction.self)),
  ("vkCreateSampler", unsafe unsafeBitCast(core_vkCreateSampler as PFN_vkCreateSampler, to: PFN_vkVoidFunction.self)),
  ("vkCreateSemaphore", unsafe unsafeBitCast(core_vkCreateSemaphore as PFN_vkCreateSemaphore, to: PFN_vkVoidFunction.self)),
  ("vkCreateShaderModule", unsafe unsafeBitCast(core_vkCreateShaderModule as PFN_vkCreateShaderModule, to: PFN_vkVoidFunction.self)),
  ("vkCreateSwapchainKHR", unsafe unsafeBitCast(core_vkCreateSwapchainKHR as PFN_vkCreateSwapchainKHR, to: PFN_vkVoidFunction.self)),
  ("vkCreateVectraWindowSurfaceVECTRA", unsafe unsafeBitCast(core_vkCreateVectraWindowSurfaceVECTRA as PFN_vkCreateVectraWindowSurfaceVECTRA, to: PFN_vkVoidFunction.self)),
  ("vkDestroyBuffer", unsafe unsafeBitCast(core_vkDestroyBuffer as PFN_vkDestroyBuffer, to: PFN_vkVoidFunction.self)),
  ("vkDestroyBufferView", unsafe unsafeBitCast(core_vkDestroyBufferView as PFN_vkDestroyBufferView, to: PFN_vkVoidFunction.self)),
  ("vkDestroyCommandPool", unsafe unsafeBitCast(core_vkDestroyCommandPool as PFN_vkDestroyCommandPool, to: PFN_vkVoidFunction.self)),
  ("vkDestroyDescriptorPool", unsafe unsafeBitCast(core_vkDestroyDescriptorPool as PFN_vkDestroyDescriptorPool, to: PFN_vkVoidFunction.self)),
  ("vkDestroyDescriptorSetLayout", unsafe unsafeBitCast(core_vkDestroyDescriptorSetLayout as PFN_vkDestroyDescriptorSetLayout, to: PFN_vkVoidFunction.self)),
  ("vkDestroyDevice", unsafe unsafeBitCast(core_vkDestroyDevice as PFN_vkDestroyDevice, to: PFN_vkVoidFunction.self)),
  ("vkDestroyEvent", unsafe unsafeBitCast(core_vkDestroyEvent as PFN_vkDestroyEvent, to: PFN_vkVoidFunction.self)),
  ("vkDestroyFence", unsafe unsafeBitCast(core_vkDestroyFence as PFN_vkDestroyFence, to: PFN_vkVoidFunction.self)),
  ("vkDestroyFramebuffer", unsafe unsafeBitCast(core_vkDestroyFramebuffer as PFN_vkDestroyFramebuffer, to: PFN_vkVoidFunction.self)),
  ("vkDestroyImage", unsafe unsafeBitCast(core_vkDestroyImage as PFN_vkDestroyImage, to: PFN_vkVoidFunction.self)),
  ("vkDestroyImageView", unsafe unsafeBitCast(core_vkDestroyImageView as PFN_vkDestroyImageView, to: PFN_vkVoidFunction.self)),
  ("vkDestroyInstance", unsafe unsafeBitCast(core_vkDestroyInstance as PFN_vkDestroyInstance, to: PFN_vkVoidFunction.self)),
  ("vkDestroyPipeline", unsafe unsafeBitCast(core_vkDestroyPipeline as PFN_vkDestroyPipeline, to: PFN_vkVoidFunction.self)),
  ("vkDestroyPipelineCache", unsafe unsafeBitCast(core_vkDestroyPipelineCache as PFN_vkDestroyPipelineCache, to: PFN_vkVoidFunction.self)),
  ("vkDestroyPipelineLayout", unsafe unsafeBitCast(core_vkDestroyPipelineLayout as PFN_vkDestroyPipelineLayout, to: PFN_vkVoidFunction.self)),
  ("vkDestroyQueryPool", unsafe unsafeBitCast(core_vkDestroyQueryPool as PFN_vkDestroyQueryPool, to: PFN_vkVoidFunction.self)),
  ("vkDestroyRenderPass", unsafe unsafeBitCast(core_vkDestroyRenderPass as PFN_vkDestroyRenderPass, to: PFN_vkVoidFunction.self)),
  ("vkDestroySampler", unsafe unsafeBitCast(core_vkDestroySampler as PFN_vkDestroySampler, to: PFN_vkVoidFunction.self)),
  ("vkDestroySemaphore", unsafe unsafeBitCast(core_vkDestroySemaphore as PFN_vkDestroySemaphore, to: PFN_vkVoidFunction.self)),
  ("vkDestroyShaderModule", unsafe unsafeBitCast(core_vkDestroyShaderModule as PFN_vkDestroyShaderModule, to: PFN_vkVoidFunction.self)),
  ("vkDestroySurfaceKHR", unsafe unsafeBitCast(core_vkDestroySurfaceKHR as PFN_vkDestroySurfaceKHR, to: PFN_vkVoidFunction.self)),
  ("vkDestroySwapchainKHR", unsafe unsafeBitCast(core_vkDestroySwapchainKHR as PFN_vkDestroySwapchainKHR, to: PFN_vkVoidFunction.self)),
  ("vkDeviceWaitIdle", unsafe unsafeBitCast(core_vkDeviceWaitIdle as PFN_vkDeviceWaitIdle, to: PFN_vkVoidFunction.self)),
  ("vkEndCommandBuffer", unsafe unsafeBitCast(core_vkEndCommandBuffer as PFN_vkEndCommandBuffer, to: PFN_vkVoidFunction.self)),
  ("vkEnumerateDeviceExtensionProperties", unsafe unsafeBitCast(core_vkEnumerateDeviceExtensionProperties as PFN_vkEnumerateDeviceExtensionProperties, to: PFN_vkVoidFunction.self)),
  ("vkEnumerateDeviceLayerProperties", unsafe unsafeBitCast(core_vkEnumerateDeviceLayerProperties as PFN_vkEnumerateDeviceLayerProperties, to: PFN_vkVoidFunction.self)),
  ("vkEnumerateInstanceExtensionProperties", unsafe unsafeBitCast(core_vkEnumerateInstanceExtensionProperties as PFN_vkEnumerateInstanceExtensionProperties, to: PFN_vkVoidFunction.self)),
  ("vkEnumerateInstanceLayerProperties", unsafe unsafeBitCast(core_vkEnumerateInstanceLayerProperties as PFN_vkEnumerateInstanceLayerProperties, to: PFN_vkVoidFunction.self)),
  ("vkEnumerateInstanceVersion", unsafe unsafeBitCast(core_vkEnumerateInstanceVersion as PFN_vkEnumerateInstanceVersion, to: PFN_vkVoidFunction.self)),
  ("vkEnumeratePhysicalDevices", unsafe unsafeBitCast(core_vkEnumeratePhysicalDevices as PFN_vkEnumeratePhysicalDevices, to: PFN_vkVoidFunction.self)),
  ("vkFlushMappedMemoryRanges", unsafe unsafeBitCast(core_vkFlushMappedMemoryRanges as PFN_vkFlushMappedMemoryRanges, to: PFN_vkVoidFunction.self)),
  ("vkFreeCommandBuffers", unsafe unsafeBitCast(core_vkFreeCommandBuffers as PFN_vkFreeCommandBuffers, to: PFN_vkVoidFunction.self)),
  ("vkFreeDescriptorSets", unsafe unsafeBitCast(core_vkFreeDescriptorSets as PFN_vkFreeDescriptorSets, to: PFN_vkVoidFunction.self)),
  ("vkFreeMemory", unsafe unsafeBitCast(core_vkFreeMemory as PFN_vkFreeMemory, to: PFN_vkVoidFunction.self)),
  ("vkGetBufferDeviceAddress", unsafe unsafeBitCast(core_vkGetBufferDeviceAddress as PFN_vkGetBufferDeviceAddress, to: PFN_vkVoidFunction.self)),
  ("vkGetBufferMemoryRequirements", unsafe unsafeBitCast(core_vkGetBufferMemoryRequirements as PFN_vkGetBufferMemoryRequirements, to: PFN_vkVoidFunction.self)),
  ("vkGetBufferMemoryRequirements2", unsafe unsafeBitCast(core_vkGetBufferMemoryRequirements2 as PFN_vkGetBufferMemoryRequirements2, to: PFN_vkVoidFunction.self)),
  ("vkGetDescriptorEXT", unsafe unsafeBitCast(core_vkGetDescriptorEXT as PFN_vkGetDescriptorEXT, to: PFN_vkVoidFunction.self)),
  ("vkGetDescriptorSetLayoutBindingOffsetEXT", unsafe unsafeBitCast(core_vkGetDescriptorSetLayoutBindingOffsetEXT as PFN_vkGetDescriptorSetLayoutBindingOffsetEXT, to: PFN_vkVoidFunction.self)),
  ("vkGetDescriptorSetLayoutSizeEXT", unsafe unsafeBitCast(core_vkGetDescriptorSetLayoutSizeEXT as PFN_vkGetDescriptorSetLayoutSizeEXT, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceProcAddr", unsafe unsafeBitCast(core_vkGetDeviceProcAddr as PFN_vkGetDeviceProcAddr, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceQueue", unsafe unsafeBitCast(core_vkGetDeviceQueue as PFN_vkGetDeviceQueue, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceQueue2", unsafe unsafeBitCast(core_vkGetDeviceQueue2 as PFN_vkGetDeviceQueue2, to: PFN_vkVoidFunction.self)),
  ("vkGetEventStatus", unsafe unsafeBitCast(core_vkGetEventStatus as PFN_vkGetEventStatus, to: PFN_vkVoidFunction.self)),
  ("vkGetFenceStatus", unsafe unsafeBitCast(core_vkGetFenceStatus as PFN_vkGetFenceStatus, to: PFN_vkVoidFunction.self)),
  ("vkGetImageMemoryRequirements", unsafe unsafeBitCast(core_vkGetImageMemoryRequirements as PFN_vkGetImageMemoryRequirements, to: PFN_vkVoidFunction.self)),
  ("vkGetImageMemoryRequirements2", unsafe unsafeBitCast(core_vkGetImageMemoryRequirements2 as PFN_vkGetImageMemoryRequirements2, to: PFN_vkVoidFunction.self)),
  ("vkGetImageSparseMemoryRequirements", unsafe unsafeBitCast(core_vkGetImageSparseMemoryRequirements as PFN_vkGetImageSparseMemoryRequirements, to: PFN_vkVoidFunction.self)),
  ("vkGetImageSparseMemoryRequirements2", unsafe unsafeBitCast(core_vkGetImageSparseMemoryRequirements2 as PFN_vkGetImageSparseMemoryRequirements2, to: PFN_vkVoidFunction.self)),
  ("vkGetInstanceProcAddr", unsafe unsafeBitCast(core_vkGetInstanceProcAddr as PFN_vkGetInstanceProcAddr, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceFeatures", unsafe unsafeBitCast(core_vkGetPhysicalDeviceFeatures as PFN_vkGetPhysicalDeviceFeatures, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceFeatures2", unsafe unsafeBitCast(core_vkGetPhysicalDeviceFeatures2 as PFN_vkGetPhysicalDeviceFeatures2, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceFormatProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceFormatProperties as PFN_vkGetPhysicalDeviceFormatProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceFormatProperties2", unsafe unsafeBitCast(core_vkGetPhysicalDeviceFormatProperties2 as PFN_vkGetPhysicalDeviceFormatProperties2, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceImageFormatProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceImageFormatProperties as PFN_vkGetPhysicalDeviceImageFormatProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceImageFormatProperties2", unsafe unsafeBitCast(core_vkGetPhysicalDeviceImageFormatProperties2 as PFN_vkGetPhysicalDeviceImageFormatProperties2, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceMemoryProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceMemoryProperties as PFN_vkGetPhysicalDeviceMemoryProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceMemoryProperties2", unsafe unsafeBitCast(core_vkGetPhysicalDeviceMemoryProperties2 as PFN_vkGetPhysicalDeviceMemoryProperties2, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceProperties as PFN_vkGetPhysicalDeviceProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceProperties2", unsafe unsafeBitCast(core_vkGetPhysicalDeviceProperties2 as PFN_vkGetPhysicalDeviceProperties2, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceQueueFamilyProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceQueueFamilyProperties as PFN_vkGetPhysicalDeviceQueueFamilyProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceQueueFamilyProperties2", unsafe unsafeBitCast(core_vkGetPhysicalDeviceQueueFamilyProperties2 as PFN_vkGetPhysicalDeviceQueueFamilyProperties2, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceSparseImageFormatProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceSparseImageFormatProperties as PFN_vkGetPhysicalDeviceSparseImageFormatProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceSparseImageFormatProperties2", unsafe unsafeBitCast(core_vkGetPhysicalDeviceSparseImageFormatProperties2 as PFN_vkGetPhysicalDeviceSparseImageFormatProperties2, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceSurfaceCapabilitiesKHR", unsafe unsafeBitCast(core_vkGetPhysicalDeviceSurfaceCapabilitiesKHR as PFN_vkGetPhysicalDeviceSurfaceCapabilitiesKHR, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceSurfaceFormatsKHR", unsafe unsafeBitCast(core_vkGetPhysicalDeviceSurfaceFormatsKHR as PFN_vkGetPhysicalDeviceSurfaceFormatsKHR, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceSurfacePresentModesKHR", unsafe unsafeBitCast(core_vkGetPhysicalDeviceSurfacePresentModesKHR as PFN_vkGetPhysicalDeviceSurfacePresentModesKHR, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceSurfaceSupportKHR", unsafe unsafeBitCast(core_vkGetPhysicalDeviceSurfaceSupportKHR as PFN_vkGetPhysicalDeviceSurfaceSupportKHR, to: PFN_vkVoidFunction.self)),
  ("vkGetPipelineCacheData", unsafe unsafeBitCast(core_vkGetPipelineCacheData as PFN_vkGetPipelineCacheData, to: PFN_vkVoidFunction.self)),
  ("vkGetQueryPoolResults", unsafe unsafeBitCast(core_vkGetQueryPoolResults as PFN_vkGetQueryPoolResults, to: PFN_vkVoidFunction.self)),
  ("vkGetSemaphoreCounterValue", unsafe unsafeBitCast(core_vkGetSemaphoreCounterValue as PFN_vkGetSemaphoreCounterValue, to: PFN_vkVoidFunction.self)),
  ("vkGetSwapchainImagesKHR", unsafe unsafeBitCast(core_vkGetSwapchainImagesKHR as PFN_vkGetSwapchainImagesKHR, to: PFN_vkVoidFunction.self)),
  ("vkInvalidateMappedMemoryRanges", unsafe unsafeBitCast(core_vkInvalidateMappedMemoryRanges as PFN_vkInvalidateMappedMemoryRanges, to: PFN_vkVoidFunction.self)),
  ("vkMapMemory", unsafe unsafeBitCast(core_vkMapMemory as PFN_vkMapMemory, to: PFN_vkVoidFunction.self)),
  ("vkMergePipelineCaches", unsafe unsafeBitCast(core_vkMergePipelineCaches as PFN_vkMergePipelineCaches, to: PFN_vkVoidFunction.self)),
  ("vkPollVectraWindowEventsVECTRA", unsafe unsafeBitCast(core_vkPollVectraWindowEventsVECTRA as PFN_vkPollVectraWindowEventsVECTRA, to: PFN_vkVoidFunction.self)),
  ("vkQueueBindSparse", unsafe unsafeBitCast(core_vkQueueBindSparse as PFN_vkQueueBindSparse, to: PFN_vkVoidFunction.self)),
  ("vkQueuePresentKHR", unsafe unsafeBitCast(core_vkQueuePresentKHR as PFN_vkQueuePresentKHR, to: PFN_vkVoidFunction.self)),
  ("vkQueueSubmit", unsafe unsafeBitCast(core_vkQueueSubmit as PFN_vkQueueSubmit, to: PFN_vkVoidFunction.self)),
  ("vkQueueSubmit2", unsafe unsafeBitCast(core_vkQueueSubmit2 as PFN_vkQueueSubmit2, to: PFN_vkVoidFunction.self)),
  ("vkQueueWaitIdle", unsafe unsafeBitCast(core_vkQueueWaitIdle as PFN_vkQueueWaitIdle, to: PFN_vkVoidFunction.self)),
  ("vkResetCommandBuffer", unsafe unsafeBitCast(core_vkResetCommandBuffer as PFN_vkResetCommandBuffer, to: PFN_vkVoidFunction.self)),
  ("vkResetCommandPool", unsafe unsafeBitCast(core_vkResetCommandPool as PFN_vkResetCommandPool, to: PFN_vkVoidFunction.self)),
  ("vkResetDescriptorPool", unsafe unsafeBitCast(core_vkResetDescriptorPool as PFN_vkResetDescriptorPool, to: PFN_vkVoidFunction.self)),
  ("vkResetEvent", unsafe unsafeBitCast(core_vkResetEvent as PFN_vkResetEvent, to: PFN_vkVoidFunction.self)),
  ("vkResetFences", unsafe unsafeBitCast(core_vkResetFences as PFN_vkResetFences, to: PFN_vkVoidFunction.self)),
  ("vkSetEvent", unsafe unsafeBitCast(core_vkSetEvent as PFN_vkSetEvent, to: PFN_vkVoidFunction.self)),
  ("vkSetVectraWindowFullscreenVECTRA", unsafe unsafeBitCast(core_vkSetVectraWindowFullscreenVECTRA as PFN_vkSetVectraWindowFullscreenVECTRA, to: PFN_vkVoidFunction.self)),
  ("vkSignalSemaphore", unsafe unsafeBitCast(core_vkSignalSemaphore as PFN_vkSignalSemaphore, to: PFN_vkVoidFunction.self)),
  ("vkTrimCommandPool", unsafe unsafeBitCast(core_vkTrimCommandPool as PFN_vkTrimCommandPool, to: PFN_vkVoidFunction.self)),
  ("vkUnmapMemory", unsafe unsafeBitCast(core_vkUnmapMemory as PFN_vkUnmapMemory, to: PFN_vkVoidFunction.self)),
  ("vkUpdateDescriptorSets", unsafe unsafeBitCast(core_vkUpdateDescriptorSets as PFN_vkUpdateDescriptorSets, to: PFN_vkVoidFunction.self)),
  ("vkWaitForFences", unsafe unsafeBitCast(core_vkWaitForFences as PFN_vkWaitForFences, to: PFN_vkVoidFunction.self)),
  ("vkWaitSemaphores", unsafe unsafeBitCast(core_vkWaitSemaphores as PFN_vkWaitSemaphores, to: PFN_vkVoidFunction.self)),
  ("vkEnumeratePhysicalDeviceGroups", unsafe unsafeBitCast(core_vkEnumeratePhysicalDeviceGroups as PFN_vkEnumeratePhysicalDeviceGroups, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceGroupPeerMemoryFeatures", unsafe unsafeBitCast(core_vkGetDeviceGroupPeerMemoryFeatures as PFN_vkGetDeviceGroupPeerMemoryFeatures, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDeviceMask", unsafe unsafeBitCast(core_vkCmdSetDeviceMask as PFN_vkCmdSetDeviceMask, to: PFN_vkVoidFunction.self)),
  ("vkCmdDispatchBase", unsafe unsafeBitCast(core_vkCmdDispatchBase as PFN_vkCmdDispatchBase, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceExternalBufferProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceExternalBufferProperties as PFN_vkGetPhysicalDeviceExternalBufferProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceExternalFenceProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceExternalFenceProperties as PFN_vkGetPhysicalDeviceExternalFenceProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceExternalSemaphoreProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceExternalSemaphoreProperties as PFN_vkGetPhysicalDeviceExternalSemaphoreProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetPhysicalDeviceToolProperties", unsafe unsafeBitCast(core_vkGetPhysicalDeviceToolProperties as PFN_vkGetPhysicalDeviceToolProperties, to: PFN_vkVoidFunction.self)),
  ("vkGetDescriptorSetLayoutSupport", unsafe unsafeBitCast(core_vkGetDescriptorSetLayoutSupport as PFN_vkGetDescriptorSetLayoutSupport, to: PFN_vkVoidFunction.self)),
  ("vkCreatePrivateDataSlot", unsafe unsafeBitCast(core_vkCreatePrivateDataSlot as PFN_vkCreatePrivateDataSlot, to: PFN_vkVoidFunction.self)),
  ("vkDestroyPrivateDataSlot", unsafe unsafeBitCast(core_vkDestroyPrivateDataSlot as PFN_vkDestroyPrivateDataSlot, to: PFN_vkVoidFunction.self)),
  ("vkSetPrivateData", unsafe unsafeBitCast(core_vkSetPrivateData as PFN_vkSetPrivateData, to: PFN_vkVoidFunction.self)),
  ("vkGetPrivateData", unsafe unsafeBitCast(core_vkGetPrivateData as PFN_vkGetPrivateData, to: PFN_vkVoidFunction.self)),
  ("vkCreateDescriptorUpdateTemplate", unsafe unsafeBitCast(core_vkCreateDescriptorUpdateTemplate as PFN_vkCreateDescriptorUpdateTemplate, to: PFN_vkVoidFunction.self)),
  ("vkDestroyDescriptorUpdateTemplate", unsafe unsafeBitCast(core_vkDestroyDescriptorUpdateTemplate as PFN_vkDestroyDescriptorUpdateTemplate, to: PFN_vkVoidFunction.self)),
  ("vkUpdateDescriptorSetWithTemplate", unsafe unsafeBitCast(core_vkUpdateDescriptorSetWithTemplate as PFN_vkUpdateDescriptorSetWithTemplate, to: PFN_vkVoidFunction.self)),
  ("vkCreateSamplerYcbcrConversion", unsafe unsafeBitCast(core_vkCreateSamplerYcbcrConversion as PFN_vkCreateSamplerYcbcrConversion, to: PFN_vkVoidFunction.self)),
  ("vkDestroySamplerYcbcrConversion", unsafe unsafeBitCast(core_vkDestroySamplerYcbcrConversion as PFN_vkDestroySamplerYcbcrConversion, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceMemoryCommitment", unsafe unsafeBitCast(core_vkGetDeviceMemoryCommitment as PFN_vkGetDeviceMemoryCommitment, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceMemoryOpaqueCaptureAddress", unsafe unsafeBitCast(core_vkGetDeviceMemoryOpaqueCaptureAddress as PFN_vkGetDeviceMemoryOpaqueCaptureAddress, to: PFN_vkVoidFunction.self)),
  ("vkGetBufferOpaqueCaptureAddress", unsafe unsafeBitCast(core_vkGetBufferOpaqueCaptureAddress as PFN_vkGetBufferOpaqueCaptureAddress, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceBufferMemoryRequirements", unsafe unsafeBitCast(core_vkGetDeviceBufferMemoryRequirements as PFN_vkGetDeviceBufferMemoryRequirements, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceImageMemoryRequirements", unsafe unsafeBitCast(core_vkGetDeviceImageMemoryRequirements as PFN_vkGetDeviceImageMemoryRequirements, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceImageSparseMemoryRequirements", unsafe unsafeBitCast(core_vkGetDeviceImageSparseMemoryRequirements as PFN_vkGetDeviceImageSparseMemoryRequirements, to: PFN_vkVoidFunction.self)),
  ("vkGetImageSubresourceLayout", unsafe unsafeBitCast(core_vkGetImageSubresourceLayout as PFN_vkGetImageSubresourceLayout, to: PFN_vkVoidFunction.self)),
  ("vkResetQueryPool", unsafe unsafeBitCast(core_vkResetQueryPool as PFN_vkResetQueryPool, to: PFN_vkVoidFunction.self)),
  ("vkCmdCopyQueryPoolResults", unsafe unsafeBitCast(core_vkCmdCopyQueryPoolResults as PFN_vkCmdCopyQueryPoolResults, to: PFN_vkVoidFunction.self)),
  ("vkGetRenderAreaGranularity", unsafe unsafeBitCast(core_vkGetRenderAreaGranularity as PFN_vkGetRenderAreaGranularity, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetCullMode", unsafe unsafeBitCast(core_vkCmdSetCullMode as PFN_vkCmdSetCullMode, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetFrontFace", unsafe unsafeBitCast(core_vkCmdSetFrontFace as PFN_vkCmdSetFrontFace, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetPrimitiveTopology", unsafe unsafeBitCast(core_vkCmdSetPrimitiveTopology as PFN_vkCmdSetPrimitiveTopology, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetViewportWithCount", unsafe unsafeBitCast(core_vkCmdSetViewportWithCount as PFN_vkCmdSetViewportWithCount, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetScissorWithCount", unsafe unsafeBitCast(core_vkCmdSetScissorWithCount as PFN_vkCmdSetScissorWithCount, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthTestEnable", unsafe unsafeBitCast(core_vkCmdSetDepthTestEnable as PFN_vkCmdSetDepthTestEnable, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthWriteEnable", unsafe unsafeBitCast(core_vkCmdSetDepthWriteEnable as PFN_vkCmdSetDepthWriteEnable, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthCompareOp", unsafe unsafeBitCast(core_vkCmdSetDepthCompareOp as PFN_vkCmdSetDepthCompareOp, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthBoundsTestEnable", unsafe unsafeBitCast(core_vkCmdSetDepthBoundsTestEnable as PFN_vkCmdSetDepthBoundsTestEnable, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetStencilTestEnable", unsafe unsafeBitCast(core_vkCmdSetStencilTestEnable as PFN_vkCmdSetStencilTestEnable, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetStencilOp", unsafe unsafeBitCast(core_vkCmdSetStencilOp as PFN_vkCmdSetStencilOp, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetRasterizerDiscardEnable", unsafe unsafeBitCast(core_vkCmdSetRasterizerDiscardEnable as PFN_vkCmdSetRasterizerDiscardEnable, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthBiasEnable", unsafe unsafeBitCast(core_vkCmdSetDepthBiasEnable as PFN_vkCmdSetDepthBiasEnable, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetPrimitiveRestartEnable", unsafe unsafeBitCast(core_vkCmdSetPrimitiveRestartEnable as PFN_vkCmdSetPrimitiveRestartEnable, to: PFN_vkVoidFunction.self)),
  ("vkCmdBindVertexBuffers2", unsafe unsafeBitCast(core_vkCmdBindVertexBuffers2 as PFN_vkCmdBindVertexBuffers2, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetCullModeEXT", unsafe unsafeBitCast(core_vkCmdSetCullMode as PFN_vkCmdSetCullModeEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetFrontFaceEXT", unsafe unsafeBitCast(core_vkCmdSetFrontFace as PFN_vkCmdSetFrontFaceEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetPrimitiveTopologyEXT", unsafe unsafeBitCast(core_vkCmdSetPrimitiveTopology as PFN_vkCmdSetPrimitiveTopologyEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetViewportWithCountEXT", unsafe unsafeBitCast(core_vkCmdSetViewportWithCount as PFN_vkCmdSetViewportWithCountEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetScissorWithCountEXT", unsafe unsafeBitCast(core_vkCmdSetScissorWithCount as PFN_vkCmdSetScissorWithCountEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthTestEnableEXT", unsafe unsafeBitCast(core_vkCmdSetDepthTestEnable as PFN_vkCmdSetDepthTestEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthWriteEnableEXT", unsafe unsafeBitCast(core_vkCmdSetDepthWriteEnable as PFN_vkCmdSetDepthWriteEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthCompareOpEXT", unsafe unsafeBitCast(core_vkCmdSetDepthCompareOp as PFN_vkCmdSetDepthCompareOpEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthBoundsTestEnableEXT", unsafe unsafeBitCast(core_vkCmdSetDepthBoundsTestEnable as PFN_vkCmdSetDepthBoundsTestEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetStencilTestEnableEXT", unsafe unsafeBitCast(core_vkCmdSetStencilTestEnable as PFN_vkCmdSetStencilTestEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetStencilOpEXT", unsafe unsafeBitCast(core_vkCmdSetStencilOp as PFN_vkCmdSetStencilOpEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetRasterizerDiscardEnableEXT", unsafe unsafeBitCast(core_vkCmdSetRasterizerDiscardEnable as PFN_vkCmdSetRasterizerDiscardEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthBiasEnableEXT", unsafe unsafeBitCast(core_vkCmdSetDepthBiasEnable as PFN_vkCmdSetDepthBiasEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetPrimitiveRestartEnableEXT", unsafe unsafeBitCast(core_vkCmdSetPrimitiveRestartEnable as PFN_vkCmdSetPrimitiveRestartEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdBindVertexBuffers2EXT", unsafe unsafeBitCast(core_vkCmdBindVertexBuffers2 as PFN_vkCmdBindVertexBuffers2EXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetLogicOpEXT", unsafe unsafeBitCast(core_vkCmdSetLogicOpEXT as PFN_vkCmdSetLogicOpEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetPatchControlPointsEXT", unsafe unsafeBitCast(core_vkCmdSetPatchControlPointsEXT as PFN_vkCmdSetPatchControlPointsEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetLogicOpEnableEXT", unsafe unsafeBitCast(core_vkCmdSetLogicOpEnableEXT as PFN_vkCmdSetLogicOpEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetPolygonModeEXT", unsafe unsafeBitCast(core_vkCmdSetPolygonModeEXT as PFN_vkCmdSetPolygonModeEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetDepthClampEnableEXT", unsafe unsafeBitCast(core_vkCmdSetDepthClampEnableEXT as PFN_vkCmdSetDepthClampEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetSampleMaskEXT", unsafe unsafeBitCast(core_vkCmdSetSampleMaskEXT as PFN_vkCmdSetSampleMaskEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetAlphaToCoverageEnableEXT", unsafe unsafeBitCast(core_vkCmdSetAlphaToCoverageEnableEXT as PFN_vkCmdSetAlphaToCoverageEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetColorBlendEnableEXT", unsafe unsafeBitCast(core_vkCmdSetColorBlendEnableEXT as PFN_vkCmdSetColorBlendEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetColorBlendEquationEXT", unsafe unsafeBitCast(core_vkCmdSetColorBlendEquationEXT as PFN_vkCmdSetColorBlendEquationEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetColorWriteMaskEXT", unsafe unsafeBitCast(core_vkCmdSetColorWriteMaskEXT as PFN_vkCmdSetColorWriteMaskEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdBindDescriptorBufferEmbeddedSamplersEXT", unsafe unsafeBitCast(core_vkCmdBindDescriptorBufferEmbeddedSamplersEXT as PFN_vkCmdBindDescriptorBufferEmbeddedSamplersEXT, to: PFN_vkVoidFunction.self)),
  ("vkGetBufferOpaqueCaptureDescriptorDataEXT", unsafe unsafeBitCast(core_vkGetBufferOpaqueCaptureDescriptorDataEXT as PFN_vkGetBufferOpaqueCaptureDescriptorDataEXT, to: PFN_vkVoidFunction.self)),
  ("vkGetImageOpaqueCaptureDescriptorDataEXT", unsafe unsafeBitCast(core_vkGetImageOpaqueCaptureDescriptorDataEXT as PFN_vkGetImageOpaqueCaptureDescriptorDataEXT, to: PFN_vkVoidFunction.self)),
  ("vkGetImageViewOpaqueCaptureDescriptorDataEXT", unsafe unsafeBitCast(core_vkGetImageViewOpaqueCaptureDescriptorDataEXT as PFN_vkGetImageViewOpaqueCaptureDescriptorDataEXT, to: PFN_vkVoidFunction.self)),
  ("vkGetSamplerOpaqueCaptureDescriptorDataEXT", unsafe unsafeBitCast(core_vkGetSamplerOpaqueCaptureDescriptorDataEXT as PFN_vkGetSamplerOpaqueCaptureDescriptorDataEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetRasterizationSamplesEXT", unsafe unsafeBitCast(core_vkCmdSetRasterizationSamplesEXT as PFN_vkCmdSetRasterizationSamplesEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetAlphaToOneEnableEXT", unsafe unsafeBitCast(core_vkCmdSetAlphaToOneEnableEXT as PFN_vkCmdSetAlphaToOneEnableEXT, to: PFN_vkVoidFunction.self)),
  ("vkCmdSetTessellationDomainOriginEXT", unsafe unsafeBitCast(core_vkCmdSetTessellationDomainOriginEXT as PFN_vkCmdSetTessellationDomainOriginEXT, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceGroupPresentCapabilitiesKHR", unsafe unsafeBitCast(core_vkGetDeviceGroupPresentCapabilitiesKHR as PFN_vkGetDeviceGroupPresentCapabilitiesKHR, to: PFN_vkVoidFunction.self)),
  ("vkGetDeviceGroupSurfacePresentModesKHR", unsafe unsafeBitCast(core_vkGetDeviceGroupSurfacePresentModesKHR as PFN_vkGetDeviceGroupSurfacePresentModesKHR, to: PFN_vkVoidFunction.self)),
  ("vkCreatePrivateDataSlotEXT", unsafe unsafeBitCast(core_vkCreatePrivateDataSlot as PFN_vkCreatePrivateDataSlot, to: PFN_vkVoidFunction.self)),
  ("vkDestroyPrivateDataSlotEXT", unsafe unsafeBitCast(core_vkDestroyPrivateDataSlot as PFN_vkDestroyPrivateDataSlot, to: PFN_vkVoidFunction.self)),
  ("vkSetPrivateDataEXT", unsafe unsafeBitCast(core_vkSetPrivateData as PFN_vkSetPrivateData, to: PFN_vkVoidFunction.self)),
  ("vkGetPrivateDataEXT", unsafe unsafeBitCast(core_vkGetPrivateData as PFN_vkGetPrivateData, to: PFN_vkVoidFunction.self)),
]

/// Whether the C string `name` is `s`.
private func nameIs(_ name: UnsafePointer<CChar>, _ s: StaticString) -> Bool {
  var i = 0
  let p = unsafe s.utf8Start
  while unsafe p[i] != 0, unsafe UInt8(bitPattern: name[i]) == p[i] { i += 1 }
  return unsafe p[i] == 0 && name[i] == 0
}

/// Whether the C string `name` begins with `s`.
private func nameStarts(_ name: UnsafePointer<CChar>, _ s: StaticString) -> Bool {
  var i = 0
  let p = unsafe s.utf8Start
  while unsafe p[i] != 0, unsafe UInt8(bitPattern: name[i]) == p[i] { i += 1 }
  return unsafe p[i] == 0
}

/// A command's entry point by name, or nil.
func coreProcAddress(_ name: UnsafePointer<CChar>?) -> PFN_vkVoidFunction? {
  guard let name = unsafe name else { return nil }
  for entry in coreEntries where unsafe nameIs(name, entry.name) { return entry.function }
  return nil
}

/// What a command is called with: nothing (the global ones), an instance or a physical device, or a device.
enum EntryLevel { case global, instance, device }

func entryLevel(_ name: UnsafePointer<CChar>) -> EntryLevel {
  if unsafe nameIs(name, "vkCreateInstance") || nameIs(name, "vkEnumerateInstanceVersion") || nameIs(name, "vkEnumerateInstanceExtensionProperties")
    || nameIs(name, "vkEnumerateInstanceLayerProperties") || nameIs(name, "vkGetInstanceProcAddr")
  {
    return .global
  }
  if unsafe nameStarts(name, "vkGetPhysicalDevice") || nameIs(name, "vkDestroyInstance") || nameIs(name, "vkEnumeratePhysicalDevices")
    || nameIs(name, "vkEnumeratePhysicalDeviceGroups") || nameIs(name, "vkCreateDevice") || nameIs(name, "vkEnumerateDeviceExtensionProperties")
    || nameIs(name, "vkEnumerateDeviceLayerProperties") || nameIs(name, "vkCreateHeadlessSurfaceEXT")
    || nameIs(name, "vkCreateVectraWindowSurfaceVECTRA") || nameIs(name, "vkPollVectraWindowEventsVECTRA")
    || nameIs(name, "vkSetVectraWindowFullscreenVECTRA") || nameIs(name, "vkDestroySurfaceKHR")
  {
    return .instance
  }
  return .device
}

/// The device extension a device command belongs to, or nil for a core command.
func deviceExtension(of name: UnsafePointer<CChar>) -> StaticString? {
  if unsafe nameIs(name, "vkCreateSwapchainKHR") || nameIs(name, "vkDestroySwapchainKHR") || nameIs(name, "vkGetSwapchainImagesKHR")
    || nameIs(name, "vkAcquireNextImageKHR") || nameIs(name, "vkAcquireNextImage2KHR") || nameIs(name, "vkQueuePresentKHR")
    || nameIs(name, "vkGetDeviceGroupPresentCapabilitiesKHR") || nameIs(name, "vkGetDeviceGroupSurfacePresentModesKHR")
  {
    return "VK_KHR_swapchain"
  }
  if unsafe nameIs(name, "vkCmdBindDescriptorBuffersEXT") || nameIs(name, "vkCmdSetDescriptorBufferOffsetsEXT") || nameIs(name, "vkGetDescriptorEXT")
    || nameIs(name, "vkGetDescriptorSetLayoutBindingOffsetEXT") || nameIs(name, "vkGetDescriptorSetLayoutSizeEXT")
    || nameIs(name, "vkCmdBindDescriptorBufferEmbeddedSamplersEXT") || nameIs(name, "vkGetBufferOpaqueCaptureDescriptorDataEXT")
    || nameIs(name, "vkGetImageOpaqueCaptureDescriptorDataEXT") || nameIs(name, "vkGetImageViewOpaqueCaptureDescriptorDataEXT")
    || nameIs(name, "vkGetSamplerOpaqueCaptureDescriptorDataEXT")
  {
    return "VK_EXT_descriptor_buffer"
  }
  if unsafe nameIs(name, "vkCreatePrivateDataSlotEXT") || nameIs(name, "vkDestroyPrivateDataSlotEXT") || nameIs(name, "vkSetPrivateDataEXT")
    || nameIs(name, "vkGetPrivateDataEXT")
  {
    return "VK_EXT_private_data"
  }
  // The extended dynamic state extensions' commands (the ones of Vulkan 1.3 are core: no extension).
  for e in extendedStateOne where unsafe nameIs(name, e) { return "VK_EXT_extended_dynamic_state" }
  for e in extendedStateTwo where unsafe nameIs(name, e) { return "VK_EXT_extended_dynamic_state2" }
  for e in extendedStateThree where unsafe nameIs(name, e) { return "VK_EXT_extended_dynamic_state3" }
  return nil
}

private let extendedStateOne: [StaticString] = [
  "vkCmdSetCullModeEXT",
  "vkCmdSetFrontFaceEXT",
  "vkCmdSetPrimitiveTopologyEXT",
  "vkCmdSetViewportWithCountEXT",
  "vkCmdSetScissorWithCountEXT",
  "vkCmdSetDepthTestEnableEXT",
  "vkCmdSetDepthWriteEnableEXT",
  "vkCmdSetDepthCompareOpEXT",
  "vkCmdSetDepthBoundsTestEnableEXT",
  "vkCmdSetStencilTestEnableEXT",
  "vkCmdSetStencilOpEXT",
  "vkCmdBindVertexBuffers2EXT",
]
private let extendedStateTwo: [StaticString] = [
  "vkCmdSetRasterizerDiscardEnableEXT", "vkCmdSetDepthBiasEnableEXT", "vkCmdSetPrimitiveRestartEnableEXT", "vkCmdSetLogicOpEXT",
  "vkCmdSetPatchControlPointsEXT",
]
private let extendedStateThree: [StaticString] = [
  "vkCmdSetLogicOpEnableEXT", "vkCmdSetPolygonModeEXT", "vkCmdSetDepthClampEnableEXT", "vkCmdSetSampleMaskEXT",
  "vkCmdSetAlphaToCoverageEnableEXT", "vkCmdSetColorBlendEnableEXT", "vkCmdSetColorBlendEquationEXT", "vkCmdSetColorWriteMaskEXT",
  "vkCmdSetRasterizationSamplesEXT", "vkCmdSetAlphaToOneEnableEXT", "vkCmdSetTessellationDomainOriginEXT",
]

/// The layer's vkGetInstanceProcAddr, as the loader calls a driver's: standard pointer types only. Every command of any level (the
/// loader gives an application the ones its handle's level has).
public let coreGetInstanceProcAddr: @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeRawPointer? = {
  _, name in
  return unsafe unsafeBitCast(coreProcAddress(name), to: UnsafeRawPointer?.self)
}

/// The layer's vkGetDeviceProcAddr: the device's commands, and of the extensions' only those it was made with.
func deviceProcAddress(_ device: OpaquePointer?, _ name: UnsafePointer<CChar>?) -> PFN_vkVoidFunction? {
  guard let n = unsafe name, unsafe entryLevel(n) == .device else { return nil }
  // A command of an extension is the device's only when the device was made with the extension; a handle that is no device
  // of the layer's has no extensions.
  if let extensionName = unsafe deviceExtension(of: n) {
    guard let d = unsafe Handle.get(device, DeviceObject.self) else { return nil }
    let wanted = unsafe String(cString: extensionName.utf8Start)
    var enabled = false
    for e in d.enabledExtensions where e == wanted { enabled = true }
    if !enabled { return nil }
  }
  return unsafe coreProcAddress(name)
}

public let coreGetDeviceProcAddr: @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeRawPointer? = {
  device, name in
  return unsafe unsafeBitCast(deviceProcAddress(device, name), to: UnsafeRawPointer?.self)
}
