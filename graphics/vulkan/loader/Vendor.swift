// SPDX-License-Identifier: BSD-3-Clause

// VK_VECTRA_window_surface (vulkansurface(2); D174, "Presentation, as designed"): ours, and not in vk.xml, so not
// generated. Three instance commands, given to the driver with its instance, as every instance-level trampoline does.
// vulkan_vectra.h declares them.

import TDVulkan

/// The driver's vendor command and its instance, or nil if it gives none out.
func loaderVendorCommand(_ instance: VkInstance?, _ name: StaticString) -> (PFN_vkVoidFunction, VkInstance?)? {
  guard let i = unsafe LoaderInstance.from(instance), let f = unsafe i.gipa(i.instance, loaderName(name)) else { return nil }
  return unsafe (f, i.instance)
}

@c(vkCreateVectraWindowSurfaceVECTRA)
public func vkCreateVectraWindowSurfaceVECTRA(_ instance: VkInstance?, _ pCreateInfo: UnsafePointer<VkVectraWindowSurfaceCreateInfo>?,
                                        _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                                        _ pSurface: UnsafeMutablePointer<VkSurfaceKHR?>?) -> VkResult
{
  guard let (f, driverInstance) = unsafe loaderVendorCommand(instance, "vkCreateVectraWindowSurfaceVECTRA") else {
    return VK_ERROR_EXTENSION_NOT_PRESENT
  }
  return unsafe unsafeBitCast(f, to: PFN_vkCreateVectraWindowSurfaceVECTRA.self)(driverInstance, pCreateInfo, pAllocator, pSurface)
}

@c(vkPollVectraWindowEventsVECTRA)
public func vkPollVectraWindowEventsVECTRA(_ instance: VkInstance?, _ surface: VkSurfaceKHR?,
                                           _ pEventCount: UnsafeMutablePointer<UInt32>?,
                                           _ pEvents: UnsafeMutablePointer<VkVectraWindowEventVECTRA>?) -> VkResult
{
  guard let (f, driverInstance) = unsafe loaderVendorCommand(instance, "vkPollVectraWindowEventsVECTRA") else {
    return VK_ERROR_EXTENSION_NOT_PRESENT
  }
  return unsafe unsafeBitCast(f, to: PFN_vkPollVectraWindowEventsVECTRA.self)(driverInstance, surface, pEventCount, pEvents)
}

@c(vkSetVectraWindowFullscreenVECTRA)
public func vkSetVectraWindowFullscreenVECTRA(_ instance: VkInstance?, _ surface: VkSurfaceKHR?, _ fullscreen: VkBool32) -> VkResult {
  guard let (f, driverInstance) = unsafe loaderVendorCommand(instance, "vkSetVectraWindowFullscreenVECTRA") else {
    return VK_ERROR_EXTENSION_NOT_PRESENT
  }
  return unsafe unsafeBitCast(f, to: PFN_vkSetVectraWindowFullscreenVECTRA.self)(driverInstance, surface, fullscreen)
}

/// The vendor commands the loader gives out by name (when the driver has them).
let loaderVendorEntries: [(name: StaticString, function: PFN_vkVoidFunction)] = unsafe [
  ("vkCreateVectraWindowSurfaceVECTRA",
   unsafeBitCast(vkCreateVectraWindowSurfaceVECTRA as PFN_vkCreateVectraWindowSurfaceVECTRA, to: PFN_vkVoidFunction.self)),
  ("vkPollVectraWindowEventsVECTRA",
   unsafeBitCast(vkPollVectraWindowEventsVECTRA as PFN_vkPollVectraWindowEventsVECTRA, to: PFN_vkVoidFunction.self)),
  ("vkSetVectraWindowFullscreenVECTRA",
   unsafeBitCast(vkSetVectraWindowFullscreenVECTRA as PFN_vkSetVectraWindowFullscreenVECTRA, to: PFN_vkVoidFunction.self)),
]

func loaderVendorEntry(_ pName: UnsafePointer<CChar>?) -> PFN_vkVoidFunction? {
  for e in loaderVendorEntries where unsafe equal(pName, e.name) { return e.function }
  return nil
}
