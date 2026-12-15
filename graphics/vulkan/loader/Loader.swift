// SPDX-License-Identifier: BSD-3-Clause

// Our Vulkan loader (architecture §10, principle 29; vulkanloader(2)): the Vulkan
// C ABI over the one driver a program is linked with, no layers. Written from the
// loader-driver interface Khronos publishes ("Architecture of the Vulkan Loader
// Interfaces"): a driver gives out its commands through its
// vk_icdGetInstanceProcAddr, and leaves the first word of each dispatchable
// object for the loader, which puts the driver's dispatch table there
// (generated/Dispatch.swift's trampolines read it).
//
// The driver comes from `td_vulkan_driver`, which one registry module of the
// program's defines (in standard types only: a driver's C header and ours
// declare the same types differently, so no file imports both): the hosted
// libtdvulkan.so's is Venus over vtest; on VectraOS, Venus over the GPU class
// (drivers/native) or the Vulkan layer (drivers/core/registry). An instance is
// ours: it holds the driver's instance, its table and its physical devices.

import TDVulkan

/// The program's driver: its vk_icdGetInstanceProcAddr in plain pointers
/// (VkInstance, a name, PFN_vkVoidFunction), or nil if it has none. Two
/// registries in a static link are a duplicate symbol; for tier 1's shared
/// libraries, vx library-note refuses a program with two.
@_silgen_name("td_vulkan_driver")
func registeredDriver() -> (@convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeRawPointer?)?

func driverGetInstanceProcAddr() -> PFN_vkGetInstanceProcAddr? {
  guard let f = unsafe registeredDriver() else { return nil }
  return unsafe unsafeBitCast(f, to: PFN_vkGetInstanceProcAddr.self)
}

func loaderName(_ s: StaticString) -> UnsafePointer<CChar> {
  unsafe UnsafeRawPointer(s.utf8Start).assumingMemoryBound(to: CChar.self)
}

/// Our instance: the driver's, with its table and physical devices. Nothing
/// changes after vkCreateInstance, so any thread may read it.
@safe final class LoaderInstance {
  let instance: VkInstance?
  let table: UnsafeMutablePointer<VulkanInstanceTable>
  let gipa: PFN_vkGetInstanceProcAddr
  let physicalDevices: [VkPhysicalDevice?]

  init(_ instance: VkInstance?, _ table: UnsafeMutablePointer<VulkanInstanceTable>, _ gipa: PFN_vkGetInstanceProcAddr,
       _ physicalDevices: [VkPhysicalDevice?])
  {
    unsafe self.instance = instance
    unsafe self.table = table
    unsafe self.gipa = gipa
    unsafe self.physicalDevices = physicalDevices
  }

  /// The handle the application holds: 16 bytes, the loader's word, then us.
  static func handle(_ i: LoaderInstance) -> VkInstance {
    let p = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 8)
    unsafe p.storeBytes(of: 0x01CD_C0DE, as: UInt.self)
    unsafe p.storeBytes(of: UInt(bitPattern: Unmanaged.passRetained(i).toOpaque()), toByteOffset: 8, as: UInt.self)
    return OpaquePointer(p)
  }

  static func from(_ h: VkInstance?) -> LoaderInstance? {
    guard let h = unsafe h else { return nil }
    let s = unsafe UnsafeRawPointer(h).load(fromByteOffset: 8, as: UInt.self)
    guard let p = unsafe UnsafeRawPointer(bitPattern: s) else { return nil }
    return unsafe Unmanaged<LoaderInstance>.fromOpaque(p).takeUnretainedValue()
  }
}

/// The driver's instance table and instance, for instance-level commands.
func loaderDriver(_ instance: VkInstance?) -> (UnsafeMutablePointer<VulkanInstanceTable>, VkInstance?)? {
  guard let i = unsafe LoaderInstance.from(instance) else { return nil }
  return unsafe (i.table, i.instance)
}

/// A dispatchable object's table: its first word.
func loaderInstanceTable(_ h: OpaquePointer?) -> UnsafeMutablePointer<VulkanInstanceTable>? {
  guard let h = unsafe h else { return nil }
  return unsafe UnsafeRawPointer(h).load(as: UnsafeMutablePointer<VulkanInstanceTable>?.self)
}

func loaderDeviceTable(_ h: OpaquePointer?) -> UnsafeMutablePointer<VulkanDeviceTable>? {
  guard let h = unsafe h else { return nil }
  return unsafe UnsafeRawPointer(h).load(as: UnsafeMutablePointer<VulkanDeviceTable>?.self)
}

/// Puts a table in a driver's object's first word (where it left the magic).
func loaderSetTable(_ h: OpaquePointer?, _ table: UnsafeMutableRawPointer) {
  guard let h = unsafe h else { return }
  unsafe UnsafeMutableRawPointer(h).storeBytes(of: table, as: UnsafeMutableRawPointer.self)
}

/// A device's record: its table, then its driver's vkGetDeviceProcAddr.
enum LoaderDevice {
  static var size: Int { unsafe MemoryLayout<VulkanDeviceTable>.stride + MemoryLayout<PFN_vkGetDeviceProcAddr?>.stride }
  static func gdpa(_ table: UnsafeMutablePointer<VulkanDeviceTable>) -> PFN_vkGetDeviceProcAddr? {
    unsafe UnsafeRawPointer(table).load(fromByteOffset: MemoryLayout<VulkanDeviceTable>.stride,
                                        as: PFN_vkGetDeviceProcAddr?.self)
  }
}

func equal(_ a: UnsafePointer<CChar>?, _ b: StaticString) -> Bool {
  guard let a = unsafe a else { return false }
  var i = 0
  let s = unsafe b.utf8Start
  while unsafe s[i] != 0, unsafe UInt8(bitPattern: a[i]) == s[i] { i += 1 }
  return unsafe s[i] == 0 && a[i] == 0
}

// MARK: Global commands

/// The driver's physical devices, each given its table: they carry it from the
/// start, as vkEnumeratePhysicalDeviceGroups gives them out as the driver made
/// them.
func loaderPhysicalDevices(_ table: UnsafeMutablePointer<VulkanInstanceTable>, _ instance: VkInstance?,
                           into all: inout [VkPhysicalDevice?]) -> VkResult
{
  guard let f = unsafe table.pointee.vkEnumeratePhysicalDevices else { return VK_SUCCESS }
  var r = VK_INCOMPLETE
  while r == VK_INCOMPLETE {
    var n: UInt32 = 0
    r = unsafe f(instance, &n, nil)
    guard r == VK_SUCCESS, n > 0 else { return r }
    var some = unsafe [VkPhysicalDevice?](repeating: nil, count: Int(n))
    r = unsafe f(instance, &n, &some)
    if r == VK_SUCCESS {
      for unsafe p in unsafe some.prefix(Int(n)) {
        unsafe loaderSetTable(p, UnsafeMutableRawPointer(table))
        unsafe all.append(p)
      }
    }
  }
  return r
}

@c(vkCreateInstance)
public func vkCreateInstance(_ pCreateInfo: UnsafePointer<VkInstanceCreateInfo>?,
                             _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                             _ pInstance: UnsafeMutablePointer<VkInstance?>?) -> VkResult
{
  guard let pInstance = unsafe pInstance else { return VK_ERROR_INITIALIZATION_FAILED }
  guard let gipa = unsafe driverGetInstanceProcAddr(),
    let create = unsafe unsafeBitCast(gipa(nil, loaderName("vkCreateInstance")), to: PFN_vkCreateInstance?.self)
  else { return VK_ERROR_INCOMPATIBLE_DRIVER }
  var made: VkInstance?
  let r = unsafe create(pCreateInfo, pAllocator, &made)
  guard r == VK_SUCCESS else { return r }
  guard let made = unsafe made else { return VK_ERROR_INITIALIZATION_FAILED }
  let table = UnsafeMutablePointer<VulkanInstanceTable>.allocate(capacity: 1)
  unsafe table.initialize(to: VulkanInstanceTable(gipa, made))
  unsafe loaderSetTable(made, UnsafeMutableRawPointer(table))
  var devices: [VkPhysicalDevice?] = unsafe []
  let listed = unsafe loaderPhysicalDevices(table, made, into: &devices)
  guard listed == VK_SUCCESS else {
    unsafe table.pointee.vkDestroyInstance?(made, pAllocator)
    unsafe table.deinitialize(count: 1)
    unsafe table.deallocate()
    return listed
  }
  unsafe pInstance.pointee = LoaderInstance.handle(unsafe LoaderInstance(made, table, gipa, devices))
  return VK_SUCCESS
}

@c(vkDestroyInstance)
public func vkDestroyInstance(_ instance: VkInstance?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let i = unsafe LoaderInstance.from(instance), let h = unsafe instance else { return }
  unsafe i.table.pointee.vkDestroyInstance?(i.instance, pAllocator)
  unsafe i.table.deinitialize(count: 1)
  unsafe i.table.deallocate()
  let p = unsafe UnsafeMutableRawPointer(h)
  unsafe Unmanaged<LoaderInstance>.fromOpaque(UnsafeRawPointer(bitPattern: p.load(fromByteOffset: 8, as: UInt.self))!).release()
  unsafe p.deallocate()
}

@c(vkEnumerateInstanceVersion)
public func vkEnumerateInstanceVersion(_ pApiVersion: UnsafeMutablePointer<UInt32>?) -> VkResult {
  // The driver's (a driver without the command is 1.0).
  var version: UInt32 = 1 << 22
  if let gipa = unsafe driverGetInstanceProcAddr(),
    let f = unsafe unsafeBitCast(gipa(nil, loaderName("vkEnumerateInstanceVersion")),
                                 to: PFN_vkEnumerateInstanceVersion?.self)
  {
    var v: UInt32 = 0
    if unsafe f(&v) == VK_SUCCESS { version = max(version, v) }
  }
  unsafe pApiVersion?.pointee = version
  return VK_SUCCESS
}

@c(vkEnumerateInstanceExtensionProperties)
public func vkEnumerateInstanceExtensionProperties(_ pLayerName: UnsafePointer<CChar>?,
                                                   _ pPropertyCount: UnsafeMutablePointer<UInt32>?,
                                                   _ pProperties: UnsafeMutablePointer<VkExtensionProperties>?) -> VkResult
{
  if unsafe pLayerName != nil { return VK_ERROR_LAYER_NOT_PRESENT }
  guard let pCount = unsafe pPropertyCount else { return VK_ERROR_INITIALIZATION_FAILED }
  guard let gipa = unsafe driverGetInstanceProcAddr(),
    let f = unsafe unsafeBitCast(gipa(nil, loaderName("vkEnumerateInstanceExtensionProperties")),
                                 to: PFN_vkEnumerateInstanceExtensionProperties?.self)
  else {
    unsafe pCount.pointee = 0
    return VK_SUCCESS
  }
  return unsafe f(nil, pCount, pProperties)
}

@c(vkEnumerateInstanceLayerProperties)
public func vkEnumerateInstanceLayerProperties(_ pPropertyCount: UnsafeMutablePointer<UInt32>?,
                                               _ pProperties: UnsafeMutablePointer<VkLayerProperties>?) -> VkResult
{
  unsafe pPropertyCount?.pointee = 0  // no layers
  return VK_SUCCESS
}

@c(vkEnumerateDeviceLayerProperties)
public func vkEnumerateDeviceLayerProperties(_ physicalDevice: VkPhysicalDevice?,
                                             _ pPropertyCount: UnsafeMutablePointer<UInt32>?,
                                             _ pProperties: UnsafeMutablePointer<VkLayerProperties>?) -> VkResult
{
  unsafe pPropertyCount?.pointee = 0
  return VK_SUCCESS
}

@c(vkEnumeratePhysicalDevices)
public func vkEnumeratePhysicalDevices(_ instance: VkInstance?, _ pPhysicalDeviceCount: UnsafeMutablePointer<UInt32>?,
                                       _ pPhysicalDevices: UnsafeMutablePointer<VkPhysicalDevice?>?) -> VkResult
{
  guard let i = unsafe LoaderInstance.from(instance), let pCount = unsafe pPhysicalDeviceCount else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let all = unsafe i.physicalDevices
  guard let out = unsafe pPhysicalDevices else {
    unsafe pCount.pointee = UInt32(all.count)
    return VK_SUCCESS
  }
  let n = unsafe min(Int(pCount.pointee), all.count)
  for k in 0..<n { unsafe out[k] = all[k] }
  unsafe pCount.pointee = UInt32(n)
  return unsafe n < all.count ? VK_INCOMPLETE : VK_SUCCESS
}

/// A command's entry point for vkGetInstanceProcAddr, if it is of `levels` and the driver has it.
func lookup(_ pName: UnsafePointer<CChar>?, levels: [Int], has: (StaticString) -> Bool) -> PFN_vkVoidFunction? {
  for e in loaderEntries where unsafe equal(pName, e.name) {
    guard levels.contains(e.level) else { return nil }
    let ours = loaderAlwaysNames.contains { unsafe equal(pName, $0) }
    return ours || has(e.name) ? e.function : nil
  }
  return nil
}

/// The loader's own commands which it gives out whether or not the driver has them.
let loaderAlwaysNames: [StaticString] = [
  "vkCreateInstance", "vkDestroyInstance", "vkEnumerateInstanceVersion", "vkEnumerateInstanceExtensionProperties",
  "vkEnumerateInstanceLayerProperties", "vkEnumeratePhysicalDevices", "vkGetInstanceProcAddr", "vkGetDeviceProcAddr",
  "vkEnumerateDeviceLayerProperties",
]

@c(vkGetInstanceProcAddr)
public func vkGetInstanceProcAddr(_ instance: VkInstance?, _ pName: UnsafePointer<CChar>?) -> PFN_vkVoidFunction? {
  guard let i = unsafe LoaderInstance.from(instance) else {
    return unsafe lookup(pName, levels: [0]) { _ in true }
  }
  // Any level's command, if the driver gives it out.
  if let f = unsafe lookup(pName, levels: [0, 1, 2, 3], has: { name in
    unsafe i.gipa(i.instance, loaderName(name)) != nil
  }) { return f }
  // The window surface's own, which the driver may have.
  if let f = unsafe loaderVendorEntry(pName), unsafe i.gipa(i.instance, pName) != nil { return f }
  return nil
}

/// The driver's own pointer for a device command, so a call through it costs no
/// trampoline; ours for those the loader writes by hand.
@c(vkGetDeviceProcAddr)
public func vkGetDeviceProcAddr(_ device: VkDevice?, _ pName: UnsafePointer<CChar>?) -> PFN_vkVoidFunction? {
  guard let t = unsafe loaderDeviceTable(device), let pName = unsafe pName else { return nil }
  guard let gdpa = unsafe LoaderDevice.gdpa(t) else { return nil }
  for e in loaderEntries where unsafe equal(pName, e.name) {
    guard e.level == 3 else { return nil }
    if unsafe equal(pName, "vkGetDeviceProcAddr") { return e.function }
    let theirs = unsafe gdpa(device, pName)
    let ours = loaderHandwrittenNames.contains { unsafe equal(pName, $0) }
    return unsafe ours && theirs != nil ? e.function : theirs
  }
  return nil
}

// MARK: Devices and their dispatchable objects

@c(vkCreateDevice)
public func vkCreateDevice(_ physicalDevice: VkPhysicalDevice?, _ pCreateInfo: UnsafePointer<VkDeviceCreateInfo>?,
                           _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                           _ pDevice: UnsafeMutablePointer<VkDevice?>?) -> VkResult
{
  guard let t = unsafe loaderInstanceTable(physicalDevice), let create = unsafe t.pointee.vkCreateDevice,
    let gdpa = unsafe t.pointee.vkGetDeviceProcAddr, let pDevice = unsafe pDevice
  else { return VK_ERROR_INITIALIZATION_FAILED }
  let r = unsafe create(physicalDevice, pCreateInfo, pAllocator, pDevice)
  guard r == VK_SUCCESS else { return r }
  let record = UnsafeMutableRawPointer.allocate(byteCount: LoaderDevice.size, alignment: 8)
  let table = unsafe record.bindMemory(to: VulkanDeviceTable.self, capacity: 1)
  unsafe table.initialize(to: VulkanDeviceTable(gdpa, pDevice.pointee))
  unsafe (record + MemoryLayout<VulkanDeviceTable>.stride).storeBytes(of: Optional(gdpa), as: PFN_vkGetDeviceProcAddr?.self)
  unsafe loaderSetTable(pDevice.pointee, record)
  return r
}

@c(vkDestroyDevice)
public func vkDestroyDevice(_ device: VkDevice?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let t = unsafe loaderDeviceTable(device) else { return }
  unsafe t.pointee.vkDestroyDevice?(device, pAllocator)
  unsafe t.deinitialize(count: 1)
  unsafe UnsafeMutableRawPointer(t).deallocate()
}

@c(vkGetDeviceQueue)
public func vkGetDeviceQueue(_ device: VkDevice?, _ queueFamilyIndex: UInt32, _ queueIndex: UInt32,
                             _ pQueue: UnsafeMutablePointer<VkQueue?>?)
{
  guard let t = unsafe loaderDeviceTable(device), let f = unsafe t.pointee.vkGetDeviceQueue else { return }
  unsafe f(device, queueFamilyIndex, queueIndex, pQueue)
  unsafe loaderSetTable(pQueue?.pointee, UnsafeMutableRawPointer(t))
}

@c(vkGetDeviceQueue2)
public func vkGetDeviceQueue2(_ device: VkDevice?, _ pQueueInfo: UnsafePointer<VkDeviceQueueInfo2>?,
                              _ pQueue: UnsafeMutablePointer<VkQueue?>?)
{
  guard let t = unsafe loaderDeviceTable(device), let f = unsafe t.pointee.vkGetDeviceQueue2 else { return }
  unsafe f(device, pQueueInfo, pQueue)
  unsafe loaderSetTable(pQueue?.pointee, UnsafeMutableRawPointer(t))
}

@c(vkAllocateCommandBuffers)
public func vkAllocateCommandBuffers(_ device: VkDevice?, _ pAllocateInfo: UnsafePointer<VkCommandBufferAllocateInfo>?,
                                     _ pCommandBuffers: UnsafeMutablePointer<VkCommandBuffer?>?) -> VkResult
{
  guard let t = unsafe loaderDeviceTable(device), let f = unsafe t.pointee.vkAllocateCommandBuffers else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let r = unsafe f(device, pAllocateInfo, pCommandBuffers)
  guard r == VK_SUCCESS, let out = unsafe pCommandBuffers else { return r }
  for i in 0..<Int(unsafe pAllocateInfo?.pointee.commandBufferCount ?? 0) {
    unsafe loaderSetTable(out[i], UnsafeMutableRawPointer(t))
  }
  return r
}
