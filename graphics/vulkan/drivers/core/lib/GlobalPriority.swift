// SPDX-License-Identifier: BSD-3-Clause

// VK_KHR_global_priority and VK_EXT_global_priority (D198): a device's queue asks how soon its work runs when the GPU has
// more than it can do, and the core's `GPUDevice.requestPriority` is the one mechanism under it (on Mali, the firmware's
// command stream group priority, mali(3)). Vulkan's LOW, MEDIUM, HIGH and REALTIME are the core's four; the device makes
// the queue at the one asked for, and a priority the process has no right to is VK_ERROR_NOT_PERMITTED.
//
// A device with no priorities (Venus's, a host's) doesn't list the extension.

import GPUCore
import TDVulkan

/// The core's priority for Vulkan's, or nil for a value that isn't one of the four.
func corePriority(_ p: VkQueueGlobalPriority) -> GPUPriority? {
  switch p {
  case VK_QUEUE_GLOBAL_PRIORITY_LOW: .low
  case VK_QUEUE_GLOBAL_PRIORITY_MEDIUM: .medium
  case VK_QUEUE_GLOBAL_PRIORITY_HIGH: .high
  case VK_QUEUE_GLOBAL_PRIORITY_REALTIME: .realtime
  default: nil
  }
}

func vulkanPriority(_ p: GPUPriority) -> VkQueueGlobalPriority {
  switch p {
  case .low: VK_QUEUE_GLOBAL_PRIORITY_LOW
  case .medium: VK_QUEUE_GLOBAL_PRIORITY_MEDIUM
  case .high: VK_QUEUE_GLOBAL_PRIORITY_HIGH
  case .realtime: VK_QUEUE_GLOBAL_PRIORITY_REALTIME
  }
}

/// Whether the device has queue priorities beyond the one: then the extension is the layer's.
func hasGlobalPriorities(_ gpu: any GPUDevice) -> Bool { gpu.grantedPriorities.count > 1 }

/// `VkQueueFamilyGlobalPriorityProperties` of the family, in the chain of `next`: the priorities the process may ask for,
/// lowest first. Low and medium always; high and realtime where it holds the right.
func fillQueueFamilyGlobalPriorities(_ next: UnsafeMutableRawPointer?, _ gpu: any GPUDevice) {
  var link = unsafe next
  while let q = unsafe link {
    if unsafe chainType(q) == VK_STRUCTURE_TYPE_QUEUE_FAMILY_GLOBAL_PRIORITY_PROPERTIES {
      let s = unsafe q.assumingMemoryBound(to: VkQueueFamilyGlobalPriorityProperties.self)
      let granted = gpu.grantedPriorities.sorted()
      unsafe s.pointee.priorityCount = UInt32(granted.count)
      for (i, p) in granted.enumerated() where i < 16 {
        unsafe withUnsafeMutableBytes(of: &s.pointee.priorities) { raw in
          unsafe raw.storeBytes(of: vulkanPriority(p).rawValue, toByteOffset: i * 4, as: UInt32.self)
        }
      }
    }
    unsafe link = unsafe chainNext(q)
  }
}

/// The priority a queue create info asks for, in its chain (`VkDeviceQueueGlobalPriorityCreateInfo`): `.medium` when it
/// has none (the spec's default), and nil when the value is not one of the four.
func requestedQueuePriority(_ info: VkDeviceQueueCreateInfo) -> GPUPriority? {
  var link = unsafe UnsafeMutableRawPointer(mutating: info.pNext)
  while let q = unsafe link {
    if unsafe chainType(q) == VK_STRUCTURE_TYPE_DEVICE_QUEUE_GLOBAL_PRIORITY_CREATE_INFO {
      return corePriority(unsafe q.assumingMemoryBound(to: VkDeviceQueueGlobalPriorityCreateInfo.self).pointee.globalPriority)
    }
    unsafe link = unsafe chainNext(q)
  }
  return .medium
}

/// The result of making the device's queue at the priority asked for: success, VK_ERROR_NOT_PERMITTED for a priority the
/// process has no right to, and VK_ERROR_INITIALIZATION_FAILED for a value that is none of the four or a queue that has run
/// work already at another.
func applyQueuePriority(_ priority: GPUPriority?, _ gpu: any GPUDevice) -> VkResult {
  guard let priority else { return VK_ERROR_INITIALIZATION_FAILED }
  if priority == gpu.priority { return VK_SUCCESS }
  do throws(GPUError) { try gpu.requestPriority(priority) } catch {
    return error.isNotPermitted ? VK_ERROR_NOT_PERMITTED : VK_ERROR_INITIALIZATION_FAILED
  }
  return VK_SUCCESS
}
