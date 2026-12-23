// SPDX-License-Identifier: BSD-3-Clause

// The Vulkan commands the driver implements itself; the rest pass through
// to the renderer as generated (generated/Entries.swift). These are the
// ones that make objects with state, bind queues to timelines (§14.2),
// map memory through blobs (§13.2), keep fences on vtest syncs (§14.3),
// record command buffers, or that the renderer refuses (§16.3).

import TDVenus
import Venus

public enum VenusDriver {
  /// Connects a new instance's transport; set by whoever loads the driver,
  /// before its first instance.
  public static var connect: (() -> (any VenusTransport)?)? {
    get { settings.connect }
    set { settings.connect = newValue }
  }
  /// Whether contexts use a ring (§10); direct submission otherwise.
  public static var useRing: Bool {
    get { settings.useRing }
    set { settings.useRing = newValue }
  }

  /// The settings' storage: a class, so that both builds see them alike
  /// (set once, before the driver runs).
  final class Settings: @unchecked Sendable {
    var connect: (() -> (any VenusTransport)?)?
    var useRing = true
  }
  static let settings = Settings()
  /// What the driver reports: Vulkan 1.3, as `venusSelection`.
  public static let apiVersion: UInt32 = 1 << 22 | 3 << 12

  /// A command's entry point by name, or nil.
  public static func procAddress(_ name: UnsafePointer<CChar>?) -> PFN_vkVoidFunction? {
    guard let name = unsafe name else { return nil }
    for entry in venusEntries {
      var i = 0
      let s = unsafe entry.name.utf8Start
      while unsafe s[i] != 0, unsafe UInt8(bitPattern: name[i]) == s[i] { i += 1 }
      if unsafe s[i] == 0 && name[i] == 0 { return entry.function }
    }
    return nil
  }
}

/// A command's result when the transport failed.
let lostResult = VK_ERROR_DEVICE_LOST

func state<T: VenusState>(_ h: OpaquePointer?, _ type: T.Type) -> T? { unsafe VenusHandle.state(h) as? T }

// MARK: Instance

func venus_vkEnumerateInstanceVersion(_ pApiVersion: UnsafeMutablePointer<UInt32>?) -> VkResult {
  unsafe pApiVersion?.pointee = VenusDriver.apiVersion
  return VK_SUCCESS
}

func venus_vkEnumerateInstanceExtensionProperties(_ pLayerName: UnsafePointer<CChar>?,
                                                  _ pPropertyCount: UnsafeMutablePointer<UInt32>?,
                                                  _ pProperties: UnsafeMutablePointer<VkExtensionProperties>?) -> VkResult
{
  if unsafe pLayerName != nil { return VK_ERROR_LAYER_NOT_PRESENT }
  unsafe pPropertyCount?.pointee = 0
  return VK_SUCCESS
}

func venus_vkEnumerateInstanceLayerProperties(_ pPropertyCount: UnsafeMutablePointer<UInt32>?,
                                              _ pProperties: UnsafeMutablePointer<VkLayerProperties>?) -> VkResult
{
  unsafe pPropertyCount?.pointee = 0
  return VK_SUCCESS
}

func venus_vkCreateInstance(_ pCreateInfo: UnsafePointer<VkInstanceCreateInfo>?,
                            _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                            _ pInstance: UnsafeMutablePointer<VkInstance?>?) -> VkResult
{
  guard let info = unsafe pCreateInfo, let pInstance = unsafe pInstance else { return VK_ERROR_INITIALIZATION_FAILED }
  // No layers, and no instance extensions yet (the renderer enables its own).
  if unsafe info.pointee.enabledLayerCount > 0 { return VK_ERROR_LAYER_NOT_PRESENT }
  if unsafe info.pointee.enabledExtensionCount > 0 { return VK_ERROR_EXTENSION_NOT_PRESENT }
  guard let transport = VenusDriver.connect?(), let context = try? VenusContext(transport, direct: !VenusDriver.useRing)
  else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let instance = InstanceState(context)
  do {
    return try context.locked { () throws(VenusLost) -> VkResult in
      let h = unsafe VenusHandle.make(id: context.newID(), state: instance, dispatchable: true)
      var handle: VkInstance? = unsafe h
      var copy = unsafe info.pointee
      let r = try unsafe context.call(Venus.vkCreateInstance_replySize(&copy, nil, &handle),
                                      { e in unsafe Venus.vkCreateInstance(&e, reply: true, &copy, nil, &handle) },
                                      { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                        try unsafe Venus.vkCreateInstance_reply(&d, &copy, nil, &handle)
                                      })
      guard r == VK_SUCCESS else {
        unsafe VenusHandle.free(h)
        return r
      }
      unsafe pInstance.pointee = h
      return r
    }
  } catch {
    return VK_ERROR_INITIALIZATION_FAILED
  }
}

func venus_vkDestroyInstance(_ instance: VkInstance?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let s = unsafe state(instance, InstanceState.self) else { return }
  let context = s.context
  _ = try? context.locked { () throws(VenusLost) in
    try context.send { e in unsafe Venus.vkDestroyInstance(&e, reply: false, instance, nil) }
    try context.flush()
  }
  for unsafe p in unsafe s.physicalDevices { unsafe VenusHandle.free(p) }
  unsafe VenusHandle.free(instance)
}

func venus_vkEnumeratePhysicalDevices(_ instance: VkInstance?, _ pPhysicalDeviceCount: UnsafeMutablePointer<UInt32>?,
                                      _ pPhysicalDevices: UnsafeMutablePointer<VkPhysicalDevice?>?) -> VkResult
{
  guard let s = unsafe state(instance, InstanceState.self), let pCount = unsafe pPhysicalDeviceCount else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let context = s.context
  do {
    try context.locked { () throws(VenusLost) in
      guard !s.enumerated else { return }
      // The count, then ids for that many, which binds them (§9).
      var count: UInt32 = 0
      _ = try unsafe context.call(Venus.vkEnumeratePhysicalDevices_replySize(instance, &count, nil),
                                  { e in unsafe Venus.vkEnumeratePhysicalDevices(&e, reply: true, instance, &count, nil) },
                                  { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                    try unsafe Venus.vkEnumeratePhysicalDevices_reply(&d, instance, &count, nil)
                                  })
      var handles: [VkPhysicalDevice?] = unsafe []
      var states: [PhysicalDeviceState] = []
      for _ in 0..<count {
        let p = PhysicalDeviceState(context)
        states.append(p)
        unsafe handles.append(VenusHandle.make(id: context.newID(), state: p, dispatchable: true))
      }
      if count > 0 {
        _ = try handles.withUnsafeMutableBufferPointer { b throws(VenusLost) -> VkResult in
          try unsafe context.call(Venus.vkEnumeratePhysicalDevices_replySize(instance, &count, b.baseAddress),
                                  { e in unsafe Venus.vkEnumeratePhysicalDevices(&e, reply: true, instance, &count, b.baseAddress) },
                                  { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                    try unsafe Venus.vkEnumeratePhysicalDevices_reply(&d, instance, &count, b.baseAddress)
                                  })
        }
      }
      for unsafe (h, p) in unsafe zip(handles, states) {
        try unsafe context.call(Venus.vkGetPhysicalDeviceMemoryProperties_replySize(h, &p.memory),
                                { e in unsafe Venus.vkGetPhysicalDeviceMemoryProperties(&e, reply: true, h, &p.memory) },
                                { (d: inout VenusDecoder) throws(VenusError) in
                                  try unsafe Venus.vkGetPhysicalDeviceMemoryProperties_reply(&d, h, &p.memory)
                                })
      }
      unsafe s.physicalDevices = handles.compactMap { unsafe $0 }
      s.enumerated = true
    }
  } catch {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let all = unsafe s.physicalDevices
  guard let out = unsafe pPhysicalDevices else {
    unsafe pCount.pointee = UInt32(all.count)
    return VK_SUCCESS
  }
  let n = unsafe min(Int(unsafe pCount.pointee), all.count)
  for i in 0..<n { unsafe out[i] = all[i] }
  unsafe pCount.pointee = UInt32(n)
  return unsafe n < all.count ? VK_INCOMPLETE : VK_SUCCESS
}

/// The version a physical device reports: no more than the driver's or
/// the renderer's protocol's (§15).
func clamp(_ version: UInt32, _ context: VenusContext) -> UInt32 {
  min(version, VenusDriver.apiVersion, context.rendererVersion & ~0xFFF)
}

func venus_vkGetPhysicalDeviceProperties(_ physicalDevice: VkPhysicalDevice?,
                                         _ pProperties: UnsafeMutablePointer<VkPhysicalDeviceProperties>?)
{
  guard let context = unsafe VenusHandle.context(physicalDevice), let p = unsafe pProperties else { return }
  _ = try? context.locked { () throws(VenusLost) in
    try unsafe context.call(Venus.vkGetPhysicalDeviceProperties_replySize(physicalDevice, p),
                            { e in unsafe Venus.vkGetPhysicalDeviceProperties(&e, reply: true, physicalDevice, p) },
                            { (d: inout VenusDecoder) throws(VenusError) in
                              try unsafe Venus.vkGetPhysicalDeviceProperties_reply(&d, physicalDevice, p)
                            })
  }
  unsafe p.pointee.apiVersion = clamp(p.pointee.apiVersion, context)
}

func venus_vkGetPhysicalDeviceProperties2(_ physicalDevice: VkPhysicalDevice?,
                                          _ pProperties: UnsafeMutablePointer<VkPhysicalDeviceProperties2>?)
{
  guard let context = unsafe VenusHandle.context(physicalDevice), let p = unsafe pProperties else { return }
  _ = try? context.locked { () throws(VenusLost) in
    try unsafe context.call(Venus.vkGetPhysicalDeviceProperties2_replySize(physicalDevice, p),
                            { e in unsafe Venus.vkGetPhysicalDeviceProperties2(&e, reply: true, physicalDevice, p) },
                            { (d: inout VenusDecoder) throws(VenusError) in
                              try unsafe Venus.vkGetPhysicalDeviceProperties2_reply(&d, physicalDevice, p)
                            })
  }
  unsafe p.pointee.properties.apiVersion = clamp(p.pointee.properties.apiVersion, context)
}

/// Extensions the driver implements itself, never sent to the renderer:
/// VK_FUCHSIA_external_memory where the transport can export a blob's VMO.
func clientExtensions(_ context: VenusContext) -> [StaticString] {
  context.canExportVMOs ? ["VK_FUCHSIA_external_memory"] : []
}

/// The renderer's device extensions the driver forwards, by name and
/// number: their structs are on the wire (venusRendererExtensions), and
/// the driver adds nothing of its own to them. Each is offered where the
/// renderer's device offers it and its protocol carries it.
let forwardedExtensions: [(name: StaticString, number: Int)] = [
  ("VK_EXT_custom_border_color", 288), ("VK_EXT_extended_dynamic_state2", 378), ("VK_EXT_extended_dynamic_state3", 456),
]

/// Whether the bytes of `name` (no terminator) are `s`'s.
func sameName(_ name: [UInt8], _ s: StaticString) -> Bool {
  guard name.count == s.utf8CodeUnitCount else { return false }
  let p = unsafe s.utf8Start
  for i in 0..<name.count where unsafe p[i] != name[i] { return false }
  return true
}

/// Which of `forwardedExtensions` a renderer's device offers (its names
/// and spec versions) and its protocol carries (the capset's mask).
func forwardable(offered: [(name: [UInt8], specVersion: UInt32)], mask: [UInt32]) -> [(index: Int, specVersion: UInt32)] {
  var out: [(index: Int, specVersion: UInt32)] = []
  for i in 0..<forwardedExtensions.count where VenusContext.carries(mask, extension: forwardedExtensions[i].number) {
    for o in offered where sameName(o.name, forwardedExtensions[i].name) {
      out.append((i, o.specVersion))
      break
    }
  }
  return out
}

/// The forwarded extensions the renderer offers for `physicalDevice`,
/// asked of it once. Takes the lock.
func forwarded(_ physicalDevice: VkPhysicalDevice?) -> [(index: Int, specVersion: UInt32)] {
  guard let s = unsafe state(physicalDevice, PhysicalDeviceState.self) else { return [] }
  if let f = s.forwarded { return f }
  let context = s.context
  let offered: [(name: [UInt8], specVersion: UInt32)]? = try? context.locked {
    () throws(VenusLost) -> [(name: [UInt8], specVersion: UInt32)] in
    var count: UInt32 = 0
    _ = try unsafe context.call(Venus.vkEnumerateDeviceExtensionProperties_replySize(physicalDevice, nil, &count, nil),
                                { e in unsafe Venus.vkEnumerateDeviceExtensionProperties(&e, reply: true, physicalDevice, nil, &count, nil) },
                                { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                  try unsafe Venus.vkEnumerateDeviceExtensionProperties_reply(&d, physicalDevice, nil, &count, nil)
                                })
    var props = [VkExtensionProperties](repeating: VkExtensionProperties(), count: Int(count))
    if count > 0 {
      _ = try props.withUnsafeMutableBufferPointer { b throws(VenusLost) -> VkResult in
        try unsafe context.call(Venus.vkEnumerateDeviceExtensionProperties_replySize(physicalDevice, nil, &count, b.baseAddress),
                                { e in unsafe Venus.vkEnumerateDeviceExtensionProperties(&e, reply: true, physicalDevice, nil, &count,
                                                                                         b.baseAddress) },
                                { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                  try unsafe Venus.vkEnumerateDeviceExtensionProperties_reply(&d, physicalDevice, nil, &count, b.baseAddress)
                                })
      }
    }
    var names: [(name: [UInt8], specVersion: UInt32)] = []
    for p in props.prefix(Int(count)) {
      var name: [UInt8] = []
      withUnsafeBytes(of: p.extensionName) { b in
        for unsafe c in unsafe b {
          if c == 0 { break }
          name.append(c)
        }
      }
      names.append((name, p.specVersion))
    }
    return names
  }
  guard let offered else { return [] }  // lost: asked again next time
  let f = forwardable(offered: offered, mask: context.extensionMask)
  s.forwarded = f
  return f
}

func venus_vkEnumerateDeviceExtensionProperties(_ physicalDevice: VkPhysicalDevice?, _ pLayerName: UnsafePointer<CChar>?,
                                                _ pPropertyCount: UnsafeMutablePointer<UInt32>?,
                                                _ pProperties: UnsafeMutablePointer<VkExtensionProperties>?) -> VkResult
{
  if unsafe pLayerName != nil { return VK_ERROR_LAYER_NOT_PRESENT }
  guard let context = unsafe VenusHandle.context(physicalDevice), let pCount = unsafe pPropertyCount else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  // Core 1.3, the driver's own, and the renderer's it forwards.
  var ours: [(name: StaticString, specVersion: UInt32)] = []
  for n in clientExtensions(context) { ours.append((n, 1)) }
  for f in unsafe forwarded(physicalDevice) { ours.append((forwardedExtensions[f.index].name, f.specVersion)) }
  guard let out = unsafe pProperties else {
    unsafe pCount.pointee = UInt32(ours.count)
    return VK_SUCCESS
  }
  let n = min(Int(unsafe pCount.pointee), ours.count)
  for i in 0..<n {
    var p = VkExtensionProperties()
    p.specVersion = ours[i].specVersion
    let name = ours[i].name
    withUnsafeMutableBytes(of: &p.extensionName) { b in
      for unsafe (k, c) in unsafe UnsafeBufferPointer(start: name.utf8Start, count: name.utf8CodeUnitCount).enumerated() {
        unsafe b[k] = c
      }
    }
    unsafe out[i] = p
  }
  unsafe pCount.pointee = UInt32(n)
  return n < ours.count ? VK_INCOMPLETE : VK_SUCCESS
}

/// Whether C string `name` is one of `names`.
func listed(_ name: UnsafePointer<CChar>?, in names: [StaticString]) -> Bool {
  guard let name = unsafe name else { return false }
  return names.contains { n in
    var i = 0
    let s = unsafe n.utf8Start
    while unsafe s[i] != 0, unsafe UInt8(bitPattern: name[i]) == s[i] { i += 1 }
    return unsafe s[i] == 0 && name[i] == 0
  }
}

func venus_vkGetMemoryZirconHandleFUCHSIA(_ device: VkDevice?,
                                         _ pGetZirconHandleInfo: UnsafePointer<VkMemoryGetZirconHandleInfoFUCHSIA>?,
                                         _ pZirconHandle: UnsafeMutablePointer<zx_handle_t>?) -> VkResult
{
  guard let info = unsafe pGetZirconHandleInfo, let m = unsafe state(info.pointee.memory, MemoryState.self),
    m.resource != 0, let vmo = m.context.transport.exportVMO(resource: m.resource)
  else { return VK_ERROR_INVALID_EXTERNAL_HANDLE }
  unsafe pZirconHandle?.pointee = vmo
  return VK_SUCCESS
}

func venus_vkEnumerateDeviceLayerProperties(_ physicalDevice: VkPhysicalDevice?,
                                            _ pPropertyCount: UnsafeMutablePointer<UInt32>?,
                                            _ pProperties: UnsafeMutablePointer<VkLayerProperties>?) -> VkResult
{
  unsafe pPropertyCount?.pointee = 0
  return VK_SUCCESS
}

func venus_vkGetInstanceProcAddr(_ instance: VkInstance?, _ pName: UnsafePointer<CChar>?) -> PFN_vkVoidFunction? {
  unsafe VenusDriver.procAddress(pName)
}

func venus_vkGetDeviceProcAddr(_ device: VkDevice?, _ pName: UnsafePointer<CChar>?) -> PFN_vkVoidFunction? {
  unsafe VenusDriver.procAddress(pName)
}

// MARK: Device and queues

func venus_vkCreateDevice(_ physicalDevice: VkPhysicalDevice?, _ pCreateInfo: UnsafePointer<VkDeviceCreateInfo>?,
                          _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                          _ pDevice: UnsafeMutablePointer<VkDevice?>?) -> VkResult
{
  guard let physical = unsafe state(physicalDevice, PhysicalDeviceState.self), let info = unsafe pCreateInfo,
    let pDevice = unsafe pDevice
  else { return VK_ERROR_INITIALIZATION_FAILED }
  // The driver's own extensions, which the renderer doesn't see, and the
  // renderer's it forwards where it offers them.
  let context = physical.context
  var offered: [StaticString] = []
  for f in unsafe forwarded(physicalDevice) { offered.append(forwardedExtensions[f.index].name) }
  var names: [UnsafePointer<CChar>?] = unsafe []
  for i in 0..<Int(unsafe info.pointee.enabledExtensionCount) {
    let name = unsafe info.pointee.ppEnabledExtensionNames?[i]
    if unsafe listed(name, in: clientExtensions(context)) { continue }
    guard unsafe listed(name, in: offered) else { return VK_ERROR_EXTENSION_NOT_PRESENT }
    unsafe names.append(name)
  }
  return unsafe names.withUnsafeBufferPointer { b in
    var forwarded = unsafe info.pointee
    unsafe forwarded.enabledExtensionCount = UInt32(b.count)
    unsafe forwarded.ppEnabledExtensionNames = b.isEmpty ? nil : b.baseAddress
    return unsafe createDevice(physicalDevice, physical, info, &forwarded, pDevice)
  }
}

/// vkCreateDevice with `forwarded`: the application's info with the
/// extensions the renderer sees.
func createDevice(_ physicalDevice: VkPhysicalDevice?, _ physical: PhysicalDeviceState, _ info: UnsafePointer<VkDeviceCreateInfo>,
                  _ forwarded: inout VkDeviceCreateInfo, _ pDevice: UnsafeMutablePointer<VkDevice?>) -> VkResult
{
  let context = physical.context
  do {
    return try context.locked { () throws(VenusLost) -> VkResult in
      let device = DeviceState(context, physical: physical)
      let h = unsafe VenusHandle.make(id: context.newID(), state: device, dispatchable: true)
      unsafe device.handle = h
      var handle: VkDevice? = unsafe h
      let r = try unsafe context.call(Venus.vkCreateDevice_replySize(physicalDevice, &forwarded, nil, &handle),
                                      { e in unsafe Venus.vkCreateDevice(&e, reply: true, physicalDevice, &forwarded, nil, &handle) },
                                      { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                        try unsafe Venus.vkCreateDevice_reply(&d, physicalDevice, &forwarded, nil, &handle)
                                      })
      guard r == VK_SUCCESS else {
        unsafe VenusHandle.free(h)
        return r
      }
      // Every queue now, each bound to a timeline of its own (§14.2). Whatever fails after the renderer
      // made the device takes it down again, with the queues' syncs and handles, so nothing is left.
      do throws(DeviceFailure) {
        for i in 0..<Int(unsafe info.pointee.queueCreateInfoCount) {
          let q = unsafe info.pointee.pQueueCreateInfos[i]
          for index in unsafe 0..<q.queueCount {
            guard let timeline = context.newTimeline() else { throw .tooMany }
            let sync: UInt32
            do throws(VenusLost) { sync = try context.transport.createSync(0) } catch {
              context.releaseTimeline(timeline)
              throw .lost
            }
            let queue = QueueState(context, device: device, timeline: timeline, sync: sync)
            let qh = unsafe VenusHandle.make(id: context.newID(), state: queue, dispatchable: true)
            unsafe device.queues.append((q.queueFamilyIndex, index, q.flags, qh))
            var qhandle: VkQueue? = unsafe qh
            var ring = unsafe VkDeviceQueueTimelineInfoMESA(sType: VK_STRUCTURE_TYPE_DEVICE_QUEUE_TIMELINE_INFO_MESA, pNext: nil,
                                                     ringIdx: timeline)
            do throws(VenusLost) {
              try withUnsafePointer(to: &ring) { ring throws(VenusLost) in
                var queueInfo = unsafe VkDeviceQueueInfo2(sType: VK_STRUCTURE_TYPE_DEVICE_QUEUE_INFO_2, pNext: UnsafeRawPointer(ring),
                                                          flags: q.flags, queueFamilyIndex: q.queueFamilyIndex, queueIndex: index)
                try context.send { e in unsafe Venus.vkGetDeviceQueue2(&e, reply: false, h, &queueInfo, &qhandle) }
              }
            } catch {
              throw .lost
            }
          }
        }
      } catch {
        try? destroy(device, context)
        return error == .tooMany ? VK_ERROR_TOO_MANY_OBJECTS : lostResult
      }
      unsafe pDevice.pointee = h
      return r
    }
  } catch {
    return lostResult
  }
}

/// Why a device couldn't be made after the renderer made it.
enum DeviceFailure: Error { case tooMany, lost }

/// Takes a device down: the renderer's, then its queues' syncs, timelines and handles, then its own handle.
/// Under the lock. The caller has the renderer's device in a state it can destroy (no work in flight, as Vulkan asks).
func destroy(_ s: DeviceState, _ context: VenusContext) throws(VenusLost) {
  defer {
    for unsafe q in unsafe s.queues {
      if let qs = unsafe state(q.handle, QueueState.self) {
        context.transport.destroySync(qs.sync)
        context.releaseTimeline(qs.timeline)
      }
      unsafe VenusHandle.free(q.handle)
    }
    unsafe s.queues = []
    unsafe VenusHandle.free(s.handle)
  }
  let device = unsafe s.handle
  try context.send { e in unsafe Venus.vkDestroyDevice(&e, reply: false, device, nil) }
  try context.flush()
}

func venus_vkDestroyDevice(_ device: VkDevice?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let s = unsafe state(device, DeviceState.self) else { return }
  let context = s.context
  _ = try? context.locked { () throws(VenusLost) in try destroy(s, context) }
}

func venus_vkGetDeviceQueue(_ device: VkDevice?, _ queueFamilyIndex: UInt32, _ queueIndex: UInt32,
                            _ pQueue: UnsafeMutablePointer<VkQueue?>?)
{
  guard let s = unsafe state(device, DeviceState.self) else { return }
  unsafe pQueue?.pointee = s.queues.first { unsafe $0.family == queueFamilyIndex && $0.index == queueIndex && $0.flags == 0 }?.handle
}

func venus_vkGetDeviceQueue2(_ device: VkDevice?, _ pQueueInfo: UnsafePointer<VkDeviceQueueInfo2>?,
                             _ pQueue: UnsafeMutablePointer<VkQueue?>?)
{
  guard let s = unsafe state(device, DeviceState.self), let i = unsafe pQueueInfo?.pointee else { return }
  unsafe pQueue?.pointee = s.queues.first {
    unsafe $0.family == i.queueFamilyIndex && $0.index == i.queueIndex && $0.flags == i.flags
  }?.handle
}

/// A submission's stream, on the queue's timeline with its sync's next value: the fence it names, and
/// every wait on the queue, wait on that sync, which needs no reply and holds no lock.
func submit(_ queue: VkQueue?, _ fence: VkFence?, _ encode: (inout VenusEncoder) -> Void) -> VkResult {
  guard let q = unsafe state(queue, QueueState.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  let context = q.context
  do {
    try context.locked { () throws(VenusLost) in
      var e = VenusEncoder()
      encode(&e)
      q.submitted += 1
      try context.send(e.bytes, timeline: q.timeline, syncs: [(q.sync, q.submitted)])
      if let f = unsafe state(fence, FenceState.self) {
        f.sync = q.sync
        f.value = q.submitted
        f.signaled = false
      }
    }
    return VK_SUCCESS
  } catch {
    return lostResult
  }
}

func venus_vkQueueSubmit(_ queue: VkQueue?, _ submitCount: UInt32, _ pSubmits: UnsafePointer<VkSubmitInfo>?,
                         _ fence: VkFence?) -> VkResult
{
  unsafe submit(queue, fence) { e in unsafe Venus.vkQueueSubmit(&e, reply: false, queue, submitCount, pSubmits, fence) }
}

/// Sparse binds go in order with the queue's submissions and, like them,
/// without a reply: their semaphores are the renderer's, and the fence
/// waits for the queue's next sync value.
func venus_vkQueueBindSparse(_ queue: VkQueue?, _ bindInfoCount: UInt32, _ pBindInfo: UnsafePointer<VkBindSparseInfo>?,
                             _ fence: VkFence?) -> VkResult
{
  unsafe submit(queue, fence) { e in unsafe Venus.vkQueueBindSparse(&e, reply: false, queue, bindInfoCount, pBindInfo, fence) }
}

func venus_vkQueueSubmit2(_ queue: VkQueue?, _ submitCount: UInt32, _ pSubmits: UnsafePointer<VkSubmitInfo2>?,
                          _ fence: VkFence?) -> VkResult
{
  unsafe submit(queue, fence) { e in unsafe Venus.vkQueueSubmit2(&e, reply: false, queue, submitCount, pSubmits, fence) }
}

/// How long a wait that may still be given work sleeps between looks.
let pollChunk: UInt64 = 1_000_000

/// Waits for fences on the queues' syncs, without the lock: the lock is taken to read what each fence waits for and
/// dropped before the transport blocks. A fence that no submission has named since its reset (`value == 0`) has no
/// sync to wait on yet, so the wait looks again every `pollChunk` while it lasts, since another thread's submit may
/// name it: VK_SUCCESS, VK_TIMEOUT when `timeout` passes, or lost.
func rendererWait(_ context: VenusContext, _ device: VkDevice?, _ fences: UnsafePointer<VkFence?>?, _ count: UInt32,
                  waitAll: VkBool32, timeout: UInt64) -> VkResult
{
  var left = timeout
  let any = waitAll == 0
  while true {
    var targets: [(id: UInt32, value: UInt64)] = []
    var done = 0, never = 0
    _ = try? context.locked { () throws(VenusLost) in
      for i in 0..<Int(count) {
        guard let f = unsafe state(fences?[i], FenceState.self) else { continue }
        if f.signaled { done += 1 } else if f.value == 0 { never += 1 } else { targets.append((f.sync, f.value)) }
      }
    }
    if any ? (done > 0 || count == 0) : (never == 0 && targets.isEmpty) { return VK_SUCCESS }
    let blocked = never > 0  // another thread's submit may still name one
    let chunk = blocked ? min(left, pollChunk) : left
    if !targets.isEmpty && (any || !blocked) {
      do {
        if try context.transport.wait(targets, any: any, timeoutNanoseconds: chunk) { return VK_SUCCESS }
      } catch {
        return lostResult
      }
    } else if chunk > 0 {
      context.transport.pause(nanoseconds: chunk)
    }
    if left == UInt64.max {
      if !blocked { return VK_TIMEOUT }
      continue
    }
    guard chunk < left else { return VK_TIMEOUT }
    left -= chunk
  }
}

/// Until each queue's work is done: its sync's value, waited on outside the lock. Two threads may wait on one queue.
func idle(_ queues: [QueueState]) -> VkResult {
  guard let context = queues.first?.context else { return VK_SUCCESS }
  let targets: [(id: UInt32, value: UInt64)]
  do {
    targets = try context.locked { () throws(VenusLost) in queues.map { ($0.sync, $0.submitted) } }
    guard try context.transport.wait(targets, any: false, timeoutNanoseconds: UInt64.max) else { return lostResult }
  } catch {
    return lostResult
  }
  return VK_SUCCESS
}

func venus_vkQueueWaitIdle(_ queue: VkQueue?) -> VkResult {
  guard let q = unsafe state(queue, QueueState.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  return idle([q])
}

func venus_vkDeviceWaitIdle(_ device: VkDevice?) -> VkResult {
  guard let s = unsafe state(device, DeviceState.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  return unsafe idle(s.queues.compactMap { unsafe state($0.handle, QueueState.self) })
}

// MARK: Fences

func venus_vkCreateFence(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkFenceCreateInfo>?,
                         _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                         _ pFence: UnsafeMutablePointer<VkFence?>?) -> VkResult
{
  guard let context = unsafe VenusHandle.context(device), let info = unsafe pCreateInfo, let pFence = unsafe pFence else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  do {
    return try context.locked { () throws(VenusLost) -> VkResult in
      let fence = FenceState(context)
      fence.signaled = unsafe info.pointee.flags & 1 != 0  // VK_FENCE_CREATE_SIGNALED_BIT
      let h = unsafe VenusHandle.make(id: context.newID(), state: fence, dispatchable: false)
      var handle: VkFence? = unsafe h
      let r = try unsafe context.call(Venus.vkCreateFence_replySize(device, info, nil, &handle),
                                      { e in unsafe Venus.vkCreateFence(&e, reply: true, device, info, nil, &handle) },
                                      { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                        try unsafe Venus.vkCreateFence_reply(&d, device, info, nil, &handle)
                                      })
      guard r == VK_SUCCESS else {
        unsafe VenusHandle.free(h)
        return r
      }
      unsafe pFence.pointee = h
      return r
    }
  } catch {
    return lostResult
  }
}

func venus_vkDestroyFence(_ device: VkDevice?, _ fence: VkFence?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let context = unsafe VenusHandle.context(device), unsafe fence != nil else { return }
  _ = try? context.locked { () throws(VenusLost) in
    try context.send { e in unsafe Venus.vkDestroyFence(&e, reply: false, device, fence, nil) }
  }
  unsafe VenusHandle.free(fence)
}

func venus_vkResetFences(_ device: VkDevice?, _ fenceCount: UInt32, _ pFences: UnsafePointer<VkFence?>?) -> VkResult {
  guard let context = unsafe VenusHandle.context(device) else { return VK_ERROR_INITIALIZATION_FAILED }
  do {
    try context.locked { () throws(VenusLost) in
      for i in 0..<Int(fenceCount) {
        if let f = unsafe state(pFences?[i], FenceState.self) {
          f.signaled = false
          f.value = 0
        }
      }
      try context.send { e in unsafe Venus.vkResetFences(&e, reply: false, device, fenceCount, pFences) }
    }
    return VK_SUCCESS
  } catch {
    return lostResult
  }
}

func venus_vkGetFenceStatus(_ device: VkDevice?, _ fence: VkFence?) -> VkResult {
  guard let f = unsafe state(fence, FenceState.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  let looked = try? f.context.locked { () throws(VenusLost) in (f.signaled, f.sync, f.value) }
  guard let (signaled, sync, value) = looked else { return lostResult }
  if signaled { return VK_SUCCESS }
  guard value > 0 else { return VK_NOT_READY }
  guard let now = try? f.context.transport.readSync(sync) else { return lostResult }
  return now >= value ? VK_SUCCESS : VK_NOT_READY
}

func venus_vkWaitForFences(_ device: VkDevice?, _ fenceCount: UInt32, _ pFences: UnsafePointer<VkFence?>?,
                           _ waitAll: VkBool32, _ timeout: UInt64) -> VkResult
{
  guard let context = unsafe VenusHandle.context(device) else { return VK_ERROR_INITIALIZATION_FAILED }
  return unsafe rendererWait(context, device, pFences, fenceCount, waitAll: waitAll, timeout: timeout)
}

// MARK: Memory

func venus_vkAllocateMemory(_ device: VkDevice?, _ pAllocateInfo: UnsafePointer<VkMemoryAllocateInfo>?,
                            _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                            _ pMemory: UnsafeMutablePointer<VkDeviceMemory?>?) -> VkResult
{
  guard let dev = unsafe state(device, DeviceState.self), let info = unsafe pAllocateInfo, let pMemory = unsafe pMemory else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let context = dev.context
  do {
    return try context.locked { () throws(VenusLost) -> VkResult in
      let memory = MemoryState(context)
      let id = context.newID()
      let h = unsafe VenusHandle.make(id: id, state: memory, dispatchable: false)
      var handle: VkDeviceMemory? = unsafe h
      // Host-visible memory in whole pages: the blob is mapped for its size,
      // and a hypervisor maps only whole pages into the guest (KVM emulates
      // a partly-mapped page's accesses, and can't emulate SSE ones).
      let index = Int(unsafe info.pointee.memoryTypeIndex)
      // An index past the table is the application's error: the renderer refuses it, and it is not host-visible here.
      var flags: VkMemoryPropertyFlags = 0
      if index < 32 {
        flags = withUnsafeBytes(of: dev.physical.memory.memoryTypes) { b in
          unsafe b.load(fromByteOffset: index * MemoryLayout<VkMemoryType>.stride, as: VkMemoryType.self).propertyFlags
        }
      }
      let hostVisible = flags & 2 != 0  // VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT
      var sized = unsafe info.pointee
      if hostVisible {
        let (rounded, overflow) = unsafe sized.allocationSize.addingReportingOverflow(4095)
        // Too large to round: no device has that much memory.
        if overflow || rounded > UInt64(Int.max) { unsafe VenusHandle.free(h); return VK_ERROR_OUT_OF_DEVICE_MEMORY }
        unsafe sized.allocationSize = rounded & ~4095
      }
      memory.coherent = flags & 4 != 0  // VK_MEMORY_PROPERTY_HOST_COHERENT_BIT
      let r = try unsafe context.call(Venus.vkAllocateMemory_replySize(device, &sized, nil, &handle),
                                      { e in unsafe Venus.vkAllocateMemory(&e, reply: true, device, &sized, nil, &handle) },
                                      { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                        try unsafe Venus.vkAllocateMemory_reply(&d, device, &sized, nil, &handle)
                                      })
      guard r == VK_SUCCESS else {
        unsafe VenusHandle.free(h)
        return r
      }
      // Host-visible memory comes to us as a blob (§13.2).
      if hostVisible {
        let size = unsafe Int(sized.allocationSize)
        let blob: (resource: UInt32, address: UnsafeMutableRawPointer?)
        do throws(VenusLost) {
          unsafe blob = try context.transport.createBlob(id: id, size: size, flags: VenusBlob.mappable)
        } catch {
          // The renderer has the memory and we can't reach it: given back, and none left for the application. (A transport that is gone
          // says so at the next command.)
          try context.send { e in unsafe Venus.vkFreeMemory(&e, reply: false, device, handle, nil) }
          unsafe VenusHandle.free(h)
          return VK_ERROR_OUT_OF_DEVICE_MEMORY
        }
        memory.resource = unsafe blob.resource
        unsafe memory.address = blob.address
        memory.size = size
      }
      unsafe pMemory.pointee = h
      return r
    }
  } catch {
    return lostResult
  }
}

func venus_vkFreeMemory(_ device: VkDevice?, _ memory: VkDeviceMemory?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let m = unsafe state(memory, MemoryState.self) else { return }
  let context = m.context
  _ = try? context.locked { () throws(VenusLost) in
    if m.resource != 0 { unsafe context.transport.release(resource: m.resource, address: m.address, size: m.size) }
    try context.send { e in unsafe Venus.vkFreeMemory(&e, reply: false, device, memory, nil) }
  }
  unsafe VenusHandle.free(memory)
}

func venus_vkMapMemory(_ device: VkDevice?, _ memory: VkDeviceMemory?, _ offset: VkDeviceSize, _ size: VkDeviceSize,
                       _ flags: VkMemoryMapFlags, _ ppData: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> VkResult
{
  guard let m = unsafe state(memory, MemoryState.self), let address = unsafe m.address else {
    return VK_ERROR_MEMORY_MAP_FAILED
  }
  unsafe ppData?.pointee = address + Int(offset)
  return VK_SUCCESS
}

func venus_vkUnmapMemory(_ device: VkDevice?, _ memory: VkDeviceMemory?) {}

/// The ranges of non-coherent memory among `ranges`: a blob's mapping is the guest's view of host memory, and only
/// the host's driver can flush or invalidate its caches for them. Coherent ranges need nothing, and are not sent.
func nonCoherent(_ count: UInt32, _ ranges: UnsafePointer<VkMappedMemoryRange>?) -> [VkMappedMemoryRange] {
  var out: [VkMappedMemoryRange] = unsafe []
  for i in 0..<Int(count) {
    guard let r = unsafe ranges?[i] else { continue }
    if let m = unsafe state(r.memory, MemoryState.self), !m.coherent { unsafe out.append(r) }
  }
  return unsafe out
}

func venus_vkFlushMappedMemoryRanges(_ device: VkDevice?, _ memoryRangeCount: UInt32,
                                     _ pMemoryRanges: UnsafePointer<VkMappedMemoryRange>?) -> VkResult
{
  guard let context = unsafe VenusHandle.context(device) else { return VK_ERROR_INITIALIZATION_FAILED }
  var ranges = unsafe nonCoherent(memoryRangeCount, pMemoryRanges)
  guard unsafe !ranges.isEmpty else { return VK_SUCCESS }
  let n = unsafe UInt32(ranges.count)
  do {
    return try unsafe ranges.withUnsafeBufferPointer { b throws(VenusLost) -> VkResult in
      try context.locked { () throws(VenusLost) -> VkResult in
        try unsafe context.call(Venus.vkFlushMappedMemoryRanges_replySize(device, n, b.baseAddress),
                                { e in unsafe Venus.vkFlushMappedMemoryRanges(&e, reply: true, device, n, b.baseAddress) },
                                { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                  try unsafe Venus.vkFlushMappedMemoryRanges_reply(&d, device, n, b.baseAddress)
                                })
      }
    }
  } catch {
    return lostResult
  }
}

func venus_vkInvalidateMappedMemoryRanges(_ device: VkDevice?, _ memoryRangeCount: UInt32,
                                          _ pMemoryRanges: UnsafePointer<VkMappedMemoryRange>?) -> VkResult
{
  guard let context = unsafe VenusHandle.context(device) else { return VK_ERROR_INITIALIZATION_FAILED }
  var ranges = unsafe nonCoherent(memoryRangeCount, pMemoryRanges)
  guard unsafe !ranges.isEmpty else { return VK_SUCCESS }
  let n = unsafe UInt32(ranges.count)
  do {
    return try unsafe ranges.withUnsafeBufferPointer { b throws(VenusLost) -> VkResult in
      try context.locked { () throws(VenusLost) -> VkResult in
        try unsafe context.call(Venus.vkInvalidateMappedMemoryRanges_replySize(device, n, b.baseAddress),
                                { e in unsafe Venus.vkInvalidateMappedMemoryRanges(&e, reply: true, device, n, b.baseAddress) },
                                { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                  try unsafe Venus.vkInvalidateMappedMemoryRanges_reply(&d, device, n, b.baseAddress)
                                })
      }
    }
  } catch {
    return lostResult
  }
}

// MARK: Command pools and buffers

func venus_vkCreateCommandPool(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkCommandPoolCreateInfo>?,
                               _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                               _ pCommandPool: UnsafeMutablePointer<VkCommandPool?>?) -> VkResult
{
  guard let context = unsafe VenusHandle.context(device), let pCommandPool = unsafe pCommandPool else { return lostResult }
  do {
    return try context.locked { () throws(VenusLost) -> VkResult in
      let h = unsafe VenusHandle.make(id: context.newID(), state: PoolState(context), dispatchable: false)
      var handle: VkCommandPool? = unsafe h
      let r = try unsafe context.call(Venus.vkCreateCommandPool_replySize(device, pCreateInfo, nil, &handle),
                                      { e in unsafe Venus.vkCreateCommandPool(&e, reply: true, device, pCreateInfo, nil, &handle) },
                                      { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                        try unsafe Venus.vkCreateCommandPool_reply(&d, device, pCreateInfo, nil, &handle)
                                      })
      guard r == VK_SUCCESS else {
        unsafe VenusHandle.free(h)
        return r
      }
      unsafe pCommandPool.pointee = h
      return r
    }
  } catch {
    return lostResult
  }
}

/// Destroying a pool frees the command buffers made from it (Vulkan's rule), whether or not the application
/// freed them first.
func venus_vkDestroyCommandPool(_ device: VkDevice?, _ commandPool: VkCommandPool?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let context = unsafe VenusHandle.context(device), unsafe commandPool != nil else { return }
  _ = try? context.locked { () throws(VenusLost) in
    try context.send { e in unsafe Venus.vkDestroyCommandPool(&e, reply: false, device, commandPool, nil) }
  }
  if let pool = unsafe state(commandPool, PoolState.self) {
    for unsafe b in unsafe pool.buffers { unsafe VenusHandle.free(b) }
    unsafe pool.buffers = []
  }
  unsafe VenusHandle.free(commandPool)
}

/// Resetting a pool returns its command buffers to the initial state: recordings in progress are dropped.
func venus_vkResetCommandPool(_ device: VkDevice?, _ commandPool: VkCommandPool?, _ flags: VkCommandPoolResetFlags) -> VkResult {
  guard let context = unsafe VenusHandle.context(device) else { return lostResult }
  do {
    return try context.locked { () throws(VenusLost) -> VkResult in
      if let pool = unsafe state(commandPool, PoolState.self) {
        for unsafe b in unsafe pool.buffers { unsafe state(b, CommandBufferState.self)?.encoder = VenusEncoder() }
      }
      return try unsafe context.call(Venus.vkResetCommandPool_replySize(device, commandPool, flags),
                                     { e in unsafe Venus.vkResetCommandPool(&e, reply: true, device, commandPool, flags) },
                                     { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                       try unsafe Venus.vkResetCommandPool_reply(&d, device, commandPool, flags)
                                     })
    }
  } catch {
    return lostResult
  }
}

func venus_vkAllocateCommandBuffers(_ device: VkDevice?, _ pAllocateInfo: UnsafePointer<VkCommandBufferAllocateInfo>?,
                                    _ pCommandBuffers: UnsafeMutablePointer<VkCommandBuffer?>?) -> VkResult
{
  guard let context = unsafe VenusHandle.context(device), let info = unsafe pAllocateInfo, let out = unsafe pCommandBuffers
  else { return VK_ERROR_INITIALIZATION_FAILED }
  let n = Int(unsafe info.pointee.commandBufferCount)
  do {
    return try context.locked { () throws(VenusLost) -> VkResult in
      for i in 0..<n {
        unsafe out[i] = VenusHandle.make(id: context.newID(), state: CommandBufferState(context), dispatchable: true)
      }
      let r = try unsafe context.call(Venus.vkAllocateCommandBuffers_replySize(device, info, out),
                                      { e in unsafe Venus.vkAllocateCommandBuffers(&e, reply: true, device, info, out) },
                                      { (d: inout VenusDecoder) throws(VenusError) -> VkResult in
                                        try unsafe Venus.vkAllocateCommandBuffers_reply(&d, device, info, out)
                                      })
      if r != VK_SUCCESS {
        for i in 0..<n {
          unsafe VenusHandle.free(out[i])
          unsafe out[i] = nil
        }
      } else if let pool = unsafe state(info.pointee.commandPool, PoolState.self) {
        for i in 0..<n { if let b = unsafe out[i] { unsafe pool.buffers.append(b) } }
      }
      return r
    }
  } catch {
    return lostResult
  }
}

func venus_vkFreeCommandBuffers(_ device: VkDevice?, _ commandPool: VkCommandPool?, _ commandBufferCount: UInt32,
                                _ pCommandBuffers: UnsafePointer<VkCommandBuffer?>?)
{
  guard let context = unsafe VenusHandle.context(device), let p = unsafe pCommandBuffers else { return }
  _ = try? context.locked { () throws(VenusLost) in
    try context.send { e in
      unsafe Venus.vkFreeCommandBuffers(&e, reply: false, device, commandPool, commandBufferCount, p)
    }
  }
  let pool = unsafe state(commandPool, PoolState.self)
  for i in 0..<Int(commandBufferCount) {
    guard let b = unsafe p[i] else { continue }
    if let pool, let at = unsafe pool.buffers.firstIndex(of: b) { unsafe pool.buffers.remove(at: at) }
    unsafe VenusHandle.free(b)
  }
}

func venus_vkBeginCommandBuffer(_ commandBuffer: VkCommandBuffer?, _ pBeginInfo: UnsafePointer<VkCommandBufferBeginInfo>?)
  -> VkResult
{
  guard let cb = unsafe state(commandBuffer, CommandBufferState.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  cb.encoder = VenusEncoder()
  unsafe Venus.vkBeginCommandBuffer(&cb.encoder, reply: false, commandBuffer, pBeginInfo)
  return VK_SUCCESS
}

func venus_vkEndCommandBuffer(_ commandBuffer: VkCommandBuffer?) -> VkResult {
  guard let cb = unsafe state(commandBuffer, CommandBufferState.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  unsafe Venus.vkEndCommandBuffer(&cb.encoder, reply: false, commandBuffer)
  let stream = cb.encoder.bytes
  cb.encoder = VenusEncoder()
  do {
    try cb.context.locked { () throws(VenusLost) in try cb.context.send(stream) }
    return VK_SUCCESS
  } catch {
    return lostResult
  }
}

func venus_vkResetCommandBuffer(_ commandBuffer: VkCommandBuffer?, _ flags: VkCommandBufferResetFlags) -> VkResult {
  guard let cb = unsafe state(commandBuffer, CommandBufferState.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  cb.encoder = VenusEncoder()
  do {
    try cb.context.locked { () throws(VenusLost) in
      try cb.context.send { e in unsafe Venus.vkResetCommandBuffer(&e, reply: false, commandBuffer, flags) }
    }
    return VK_SUCCESS
  } catch {
    return lostResult
  }
}
