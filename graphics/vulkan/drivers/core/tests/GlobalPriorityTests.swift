// SPDX-License-Identifier: BSD-3-Clause

// VK_KHR_global_priority over the core's queue priorities (D198), through the layer as the loader reaches it, over the Mali
// backend on a fake transport. The checks are of state: what the queue family lists, what a device creation answers, and
// the priority the device's queue has afterwards. The group's own priority is the Mali backend's tests' (GPUCoreMaliTests).

import Foundation
import GPUCore
import GPUCoreMali
import MaliFakeTransport
import TDVulkan
import Testing

@testable import VulkanCoreDriver

private func call<T>(_ name: String, _ type: T.Type) -> T {
  let p = name.withCString { coreGetInstanceProcAddr(nil, $0) }
  return unsafeBitCast(p!, to: T.self)
}

// In VulkanLayerTests' suite, under the serialized VulkanCoreDriverTests: each test sets the process-wide CoreDriver.device.
extension VulkanCoreDriverTests.VulkanLayerTests {
  /// An instance over a Mali device on a fake transport that grants `granted` (bit p: priority p).
  private func open(granted: UInt32) throws -> (physical: VkPhysicalDevice?, mali: MaliDevice) {
    let transport = FakeTransport()
    transport.grantedPriorities = granted
    let mali = try MaliDevice(transport: transport)
    CoreDriver.device = { mali }
    CoreDriver.message = nil
    var info = VkInstanceCreateInfo()
    info.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO
    var instance: VkInstance?
    #expect(call("vkCreateInstance", PFN_vkCreateInstance.self)(&info, nil, &instance) == VK_SUCCESS)
    var n: UInt32 = 1
    var physical: VkPhysicalDevice?
    #expect(call("vkEnumeratePhysicalDevices", PFN_vkEnumeratePhysicalDevices.self)(instance, &n, &physical) == VK_SUCCESS)
    return (physical, mali)
  }

  /// vkCreateDevice with one queue asking for `priority` (nil: no priority structure), and the extensions named.
  private func create(_ physical: VkPhysicalDevice?, _ priority: VkQueueGlobalPriority?, extensions: [String] = []) -> VkResult {
    var global = VkDeviceQueueGlobalPriorityCreateInfo()
    global.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_GLOBAL_PRIORITY_CREATE_INFO
    global.globalPriority = priority ?? VK_QUEUE_GLOBAL_PRIORITY_MEDIUM
    var q = VkDeviceQueueCreateInfo()
    q.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO
    q.queueCount = 1
    var d = VkDeviceCreateInfo()
    d.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO
    d.queueCreateInfoCount = 1
    var device: VkDevice?
    let names = extensions.map { strdup($0) }
    defer { for n in names { free(n) } }
    var pointers = names.map { UnsafePointer<CChar>($0) }
    d.enabledExtensionCount = UInt32(pointers.count)
    return withUnsafePointer(to: &global) { gp in
      if priority != nil { q.pNext = UnsafeRawPointer(gp) }
      return withUnsafePointer(to: &q) { qp in
        d.pQueueCreateInfos = qp
        return pointers.withUnsafeMutableBufferPointer { np in
          d.ppEnabledExtensionNames = UnsafePointer(np.baseAddress)
          return call("vkCreateDevice", PFN_vkCreateDevice.self)(physical, &d, nil, &device)
        }
      }
    }
  }

  @Test func theQueueFamilyListsWhatTheProcessMayAskFor() throws {
    for (granted, expected) in [(UInt32(0b0011), [128, 256]), (0b1111, [128, 256, 512, 1024])] as [(UInt32, [UInt32])] {
      let t = try open(granted: granted)
      var props = VkQueueFamilyGlobalPriorityProperties()
      props.sType = VK_STRUCTURE_TYPE_QUEUE_FAMILY_GLOBAL_PRIORITY_PROPERTIES
      var family = VkQueueFamilyProperties2()
      family.sType = VK_STRUCTURE_TYPE_QUEUE_FAMILY_PROPERTIES_2
      var n: UInt32 = 1
      withUnsafeMutablePointer(to: &props) { p in
        family.pNext = UnsafeMutableRawPointer(p)
        call("vkGetPhysicalDeviceQueueFamilyProperties2", PFN_vkGetPhysicalDeviceQueueFamilyProperties2.self)(t.physical, &n, &family)
      }
      #expect(props.priorityCount == UInt32(expected.count))
      let listed = withUnsafeBytes(of: props.priorities) { raw in
        (0..<Int(props.priorityCount)).map { raw.load(fromByteOffset: $0 * 4, as: UInt32.self) }
      }
      #expect(listed == expected)
    }
  }

  @Test func aQueueAskedForAPriorityTheProcessLacksIsNotPermitted() throws {
    let t = try open(granted: 0b0011)
    let enabled = ["VK_KHR_global_priority"]
    #expect(create(t.physical, VK_QUEUE_GLOBAL_PRIORITY_HIGH, extensions: enabled) == VK_ERROR_NOT_PERMITTED)
    #expect(create(t.physical, VK_QUEUE_GLOBAL_PRIORITY_REALTIME, extensions: enabled) == VK_ERROR_NOT_PERMITTED)
    #expect(t.mali.priority == .medium)
    // A value that is none of the four is no priority at all.
    #expect(create(t.physical, VkQueueGlobalPriority(rawValue: 77), extensions: enabled) == VK_ERROR_INITIALIZATION_FAILED)
  }

  @Test func theQueueIsMadeAtThePriorityAskedFor() throws {
    let t = try open(granted: 0b1111)
    #expect(create(t.physical, VK_QUEUE_GLOBAL_PRIORITY_REALTIME, extensions: ["VK_KHR_global_priority"]) == VK_SUCCESS)
    #expect(t.mali.priority == .realtime)
  }

  /// The names vkEnumerateDeviceExtensionProperties lists.
  private func listed(_ physical: VkPhysicalDevice?) -> [String] {
    let enumerate = call("vkEnumerateDeviceExtensionProperties", PFN_vkEnumerateDeviceExtensionProperties.self)
    var n: UInt32 = 0
    #expect(enumerate(physical, nil, &n, nil) == VK_SUCCESS)
    var some = [VkExtensionProperties](repeating: VkExtensionProperties(), count: Int(n))
    #expect(enumerate(physical, nil, &n, &some) == VK_SUCCESS)
    return some.prefix(Int(n)).map { e in
      withUnsafeBytes(of: e.extensionName) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
  }

  @Test func theExtensionsAreListedWhereTheDeviceHasPriorities() throws {
    let priorities = ["VK_KHR_global_priority", "VK_EXT_global_priority"]
    let t = try open(granted: 0b0011)
    let names = listed(t.physical)
    for name in priorities {
      #expect(names.contains(name))
      #expect(create(t.physical, nil, extensions: [name]) == VK_SUCCESS)
    }
    #expect(create(t.physical, nil, extensions: ["VK_NOT_AN_EXTENSION"]) == VK_ERROR_EXTENSION_NOT_PRESENT)
    // One priority alone is no choice: neither is listed, or can be enabled.
    let one = try open(granted: 0b0010)
    let without = listed(one.physical)
    #expect(!without.isEmpty)
    for name in priorities {
      #expect(!without.contains(name))
      #expect(create(one.physical, nil, extensions: [name]) == VK_ERROR_EXTENSION_NOT_PRESENT)
    }
  }
}
