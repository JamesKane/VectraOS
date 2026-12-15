// SPDX-License-Identifier: BSD-3-Clause

// The core over Vulkan (D174 section 5; gpucore(2)): the backend Venus is reached
// through under QEMU, and the one a host's own Vulkan is. It is Loinnir's
// Vulkan code moved behind the core: the device with the extension that shares
// memory as VMOs and the 1.2/1.3 features dynamic rendering, the bindless
// heap, buffer device addresses and the timeline need, the one pipeline
// layout (the heap, and a root pointer as push constants), the timeline as a
// timeline semaphore, and the layout transitions a recorded list needs.
//
// Nothing outside this module sees a Vulkan type: handles are numbers into
// this device's tables, and a list is replayed into a command buffer at
// `submit` (Replay.swift), which is where each image's layout is tracked.

@_exported import GPUCore
import Vulkan

/// A table of records, whose index (plus one) is the handle a client holds.
struct Slots<T> {
  var items: [T?] = []
  var free: [Int] = []

  mutating func insert(_ t: T) -> UInt64 {
    if let i = free.popLast() {
      items[i] = t
      return UInt64(i + 1)
    }
    items.append(t)
    return UInt64(items.count)
  }

  subscript(handle: UInt64) -> T? {
    guard handle >= 1, Int(handle) <= items.count else { return nil }
    return items[Int(handle) - 1]
  }

  mutating func remove(_ handle: UInt64) -> T? {
    guard handle >= 1, Int(handle) <= items.count, let t = items[Int(handle) - 1] else { return nil }
    items[Int(handle) - 1] = nil
    free.append(Int(handle) - 1)
    return t
  }

  var all: [T] { items.compactMap { $0 } }
}

@safe public final class VulkanDevice: GPUDevice {
  public let vk: VulkanLibrary
  @safe public let instance: VkInstance
  @safe public let physical: VkPhysicalDevice
  @safe public let device: VkDevice
  @safe public let queue: VkQueue
  public let queueFamily: UInt32
  @safe let commandPool: VkCommandPool
  public let name: String
  public let backend = "vulkan"
  public private(set) var limits = DeviceLimits()

  /// Each memory type's property flags, asked of the device once.
  let memoryTypeFlags: [VkMemoryPropertyFlags]
  let heap: Heap
  @safe let pipelineLayout: VkPipelineLayout
  @safe let timeline: VkSemaphore
  var rule = TimelineRule()
  /// The value the last sparse bind signals: a submission after it waits for it (Sparse.swift).
  var sparseBound: UInt64 = 0

  var buffers = Slots<BufferRecord>()
  var images = Slots<ImageRecord>()
  var pipelines = Slots<PipelineRecord>()
  var querySets = Slots<QueryRecord>()
  var samplers: [SamplerRecord?] = []
  /// Command buffers in flight, by the value their submission signals.
  var pending: [(value: UInt64, commands: VkCommandBuffer)] = unsafe []
  /// Command buffers the GPU is done with, for the next lists.
  var spare: [VkCommandBuffer] = unsafe []
  /// Images still in the undefined layout that a shader may reach through the heap: the next list places them.
  var unplaced: [ImageRecord] = []
  /// The layouts the list being replayed has moved images from, to put back if it is refused.
  var layoutUndo: [(ImageRecord, VkImageLayout)] = []
  /// What was freed, destroyed once the timeline passes the value it was freed at.
  var retired: [(value: UInt64, thing: Retired)] = []

  /// Whether the heap has its storage image array (`limits.features.storageImages`). Off by default: it adds a
  /// binding and two device features that boot-venus has not yet run with; the Vulkan layer turns it on.
  public static let heapStorageImageSlots: UInt32 = 1024
  /// Slots in each of the heap's two texel-buffer arrays (bindings 3 and 4), where the device has them (`texelBuffers`).
  public static let heapTexelBufferSlots: UInt32 = 1024
  /// The alignment of a texel buffer view's offset, in bytes (the device's `minTexelBufferOffsetAlignment`).
  var texelOffsetAlignment = 1

  /// What sharing images with the host's compositor needs (presenting); offscreen, a device without them will do,
  /// and gets those it has. Taken where the device has them: a VkDeviceMemory's VMO, for Radharc (natively).
  static let optionalExtensions: [StaticString] = [
    "VK_FUCHSIA_external_memory", "VK_EXT_custom_border_color", "VK_EXT_extended_dynamic_state2", "VK_EXT_extended_dynamic_state3",
  ]


  /// The first discrete GPU, else the first one. `library` is the commands to use: another driver's, reached directly
  /// (`VulkanLibrary(getInstanceProcAddr:)`); by default our loader's.
  public init(storageImages: Bool = false, texelBuffers: Bool = false, library: VulkanLibrary? = nil) throws(GPUError) {
    if let library = library {
      vk = library
    } else {
      do {
        vk = try VulkanLibrary()
      } catch {
        switch error {
        case .noLoader: throw .noLoader
        case .missing(let what): throw .unsupported("no " + what)
        case .failed(let call, let result): throw .failed(call, code: result.rawValue)
        }
      }
    }
    var c = vk.commands

    // The instance.
    var inst: VkInstance?
    let created: VkResult = "todhchai".withCString { name in
      var app = unsafe VkApplicationInfo()
      unsafe app.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO
      unsafe app.pApplicationName = unsafe name
      unsafe app.pEngineName = unsafe name
      unsafe app.apiVersion = vulkanVersion(1, 3)
      return withUnsafePointer(to: &app) { appp in
        var info = unsafe VkInstanceCreateInfo()
        unsafe info.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO
        unsafe info.pApplicationInfo = unsafe appp
        return unsafe c.vkCreateInstance!(&info, nil, &inst)
      }
    }
    guard created == VK_SUCCESS, let inst = unsafe inst else { throw .failed("vkCreateInstance", code: created.rawValue) }
    unsafe instance = inst
    unsafe vk.loadInstance(inst)
    c = vk.commands

    // The physical device: the first discrete GPU, else the first one.
    var count: UInt32 = 0
    _ = unsafe c.vkEnumeratePhysicalDevices!(inst, &count, nil)
    var all = unsafe [VkPhysicalDevice?](repeating: nil, count: Int(count))
    _ = unsafe c.vkEnumeratePhysicalDevices!(inst, &count, &all)
    let usable = unsafe all.compactMap { unsafe $0 }
    func props(_ p: VkPhysicalDevice) -> VkPhysicalDeviceProperties {
      var v = VkPhysicalDeviceProperties()
      unsafe c.vkGetPhysicalDeviceProperties!(p, &v)
      return v
    }
    guard let physical = unsafe usable.first(where: { unsafe props($0).deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU }) ?? usable.first
    else {
      unsafe c.vkDestroyInstance!(inst, nil)
      throw .noDevice("no usable Vulkan device")
    }
    self.physical = unsafe physical
    var memoryProps = VkPhysicalDeviceMemoryProperties()
    unsafe c.vkGetPhysicalDeviceMemoryProperties!(physical, &memoryProps)
    memoryTypeFlags = withUnsafeBytes(of: memoryProps.memoryTypes) { b in
      unsafe Array(b.bindMemory(to: VkMemoryType.self).prefix(Int(memoryProps.memoryTypeCount))).map { unsafe $0.propertyFlags }
    }
    let chosenName = unsafe withUnsafeBytes(of: props(physical).deviceName) { unsafe String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    name = chosenName

    // A graphics queue.
    var families: UInt32 = 0
    unsafe c.vkGetPhysicalDeviceQueueFamilyProperties!(physical, &families, nil)
    var familyProps = [VkQueueFamilyProperties](repeating: VkQueueFamilyProperties(), count: Int(families))
    unsafe c.vkGetPhysicalDeviceQueueFamilyProperties!(physical, &families, &familyProps)
    guard let graphics = familyProps.firstIndex(where: { $0.queueFlags & VK_QUEUE_GRAPHICS_BIT.rawValue != 0 }) else {
      unsafe c.vkDestroyInstance!(inst, nil)
      throw .unsupported("\(chosenName) has no graphics queue")
    }
    queueFamily = UInt32(graphics)
    let timestampBits = familyProps[graphics].timestampValidBits

    // What the device has of the features the core names; storage images in the heap need two more, asked of the device
    // only when wanted and offered.
    let have = unsafe HostFeatures.query(c, physical)
    let storageOK = unsafe storageImages && have.f12.descriptorBindingStorageImageUpdateAfterBind != 0
      && have.f12.shaderStorageImageArrayNonUniformIndexing != 0
    let texelOK = unsafe texelBuffers && have.f12.descriptorBindingUniformTexelBufferUpdateAfterBind != 0
      && have.f12.descriptorBindingStorageTexelBufferUpdateAfterBind != 0 && have.f12.shaderUniformTexelBufferArrayNonUniformIndexing != 0
      && have.f12.shaderStorageTexelBufferArrayNonUniformIndexing != 0
    let sparseQueue = familyProps[graphics].queueFlags & VK_QUEUE_SPARSE_BINDING_BIT.rawValue != 0
    var enabled = have.enabled(storageOK: storageOK, texelOK: texelOK, sparseQueue: sparseQueue)

    // The device, with the features the core uses and the ones the device has of those it names.
    var dev: VkDevice?
    let wanted = Self.optionalExtensions.filter { unsafe Self.supports(c, physical, [$0]) }
    let extensionNames = unsafe wanted.map { unsafe UnsafeRawPointer($0.utf8Start).assumingMemoryBound(to: CChar.self) }
    var priority: Float = 1
    let result: VkResult = unsafe enabled.withChain { chain in
      withUnsafePointer(to: &priority) { pp in
        var queueInfo = unsafe VkDeviceQueueCreateInfo()
        unsafe queueInfo.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO
        unsafe queueInfo.queueFamilyIndex = UInt32(graphics)
        unsafe queueInfo.queueCount = 1
        unsafe queueInfo.pQueuePriorities = unsafe pp
        return withUnsafePointer(to: &queueInfo) { qp in
          unsafe extensionNames.map { unsafe Optional($0) }.withUnsafeBufferPointer { names in
            var info = unsafe VkDeviceCreateInfo()
            unsafe info.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO
            unsafe info.pNext = chain
            unsafe info.queueCreateInfoCount = 1
            unsafe info.pQueueCreateInfos = unsafe qp
            unsafe info.enabledExtensionCount = UInt32(names.count)
            unsafe info.ppEnabledExtensionNames = names.baseAddress
            return unsafe c.vkCreateDevice!(physical, &info, nil, &dev)
          }
        }
      }
    }
    guard result == VK_SUCCESS, let dev = unsafe dev else {
      unsafe c.vkDestroyInstance!(inst, nil)
      throw .failed("vkCreateDevice on \(chosenName)", code: result.rawValue)
    }
    unsafe device = dev
    // Past here, a step that fails takes down what the earlier ones made, newest first: an init that throws never
    // runs deinit, which would have.
    var madePool: VkCommandPool?
    var madeHeap: Heap?
    var madeLayout: VkPipelineLayout?
    func abandon() {
      if let h = madeHeap { unsafe h.destroy(c, dev) }
      if let l = unsafe madeLayout { unsafe c.vkDestroyPipelineLayout!(dev, l, nil) }
      if let p = unsafe madePool { unsafe c.vkDestroyCommandPool!(dev, p, nil) }
      unsafe c.vkDestroyDevice!(dev, nil)
      unsafe c.vkDestroyInstance!(inst, nil)
    }
    do { unsafe try vk.loadDevice(dev) } catch {
      // The device's commands didn't load: the instance's loader can still destroy it.
      unsafe c.vkDestroyDevice?(dev, nil)
      unsafe c.vkDestroyInstance!(inst, nil)
      throw .failed("loading the device's commands", code: 0)
    }
    c = vk.commands
    var q: VkQueue?
    unsafe c.vkGetDeviceQueue!(dev, UInt32(graphics), 0, &q)
    queue = unsafe q!

    var poolInfo = unsafe VkCommandPoolCreateInfo()
    unsafe poolInfo.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO
    unsafe poolInfo.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT.rawValue
    unsafe poolInfo.queueFamilyIndex = UInt32(graphics)
    var pool: VkCommandPool?
    let poolMade = unsafe c.vkCreateCommandPool!(dev, &poolInfo, nil, &pool)
    guard poolMade == VK_SUCCESS, let pool = unsafe pool else {
      abandon()
      throw .failed("vkCreateCommandPool", code: poolMade.rawValue)
    }
    unsafe madePool = pool
    commandPool = unsafe pool

    // The heap, the one pipeline layout (the heap, and 16 bytes of push constants: the root pointer and 8 spare),
    // and the timeline.
    do {
      heap = try Heap(c, dev, samplerSlots: have.samplerSlots, storageImages: storageOK, texelBuffers: texelOK)
    } catch {
      abandon()
      throw error
    }
    madeHeap = heap
    var range = VkPushConstantRange(stageFlags: VK_SHADER_STAGE_ALL.rawValue, offset: 0, size: 16)
    var setLayout: VkDescriptorSetLayout? = unsafe heap.layout
    var layout: VkPipelineLayout?
    let r: VkResult = withUnsafePointer(to: &setLayout) { lp in
      withUnsafePointer(to: &range) { rp in
        var info = unsafe VkPipelineLayoutCreateInfo()
        unsafe info.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO
        unsafe info.setLayoutCount = 1
        unsafe info.pSetLayouts = unsafe lp
        unsafe info.pushConstantRangeCount = 1
        unsafe info.pPushConstantRanges = unsafe rp
        return unsafe c.vkCreatePipelineLayout!(dev, &info, nil, &layout)
      }
    }
    do { try vkCheck(r, "vkCreatePipelineLayout") } catch {
      abandon()
      throw error
    }
    unsafe madeLayout = layout
    pipelineLayout = unsafe layout!

    var typeInfo = unsafe VkSemaphoreTypeCreateInfo()
    unsafe typeInfo.sType = VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO
    unsafe typeInfo.semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE
    var semaphore: VkSemaphore?
    let s: VkResult = withUnsafePointer(to: &typeInfo) { tp in
      var info = unsafe VkSemaphoreCreateInfo()
      unsafe info.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO
      unsafe info.pNext = unsafe UnsafeRawPointer(tp)
      return unsafe c.vkCreateSemaphore!(dev, &info, nil, &semaphore)
    }
    do { try vkCheck(s, "vkCreateSemaphore (timeline)") } catch {
      abandon()
      throw error
    }
    timeline = unsafe semaphore!

    let l = unsafe have.deviceLimits(c, physical, storageOK: storageOK, texelOK: texelOK, timestampBits: timestampBits,
                                     queueFlags: familyProps[graphics].queueFlags)
    limits = l
    texelOffsetAlignment = max(1, Int(have.limits.minTexelBufferOffsetAlignment))
    samplers = [SamplerRecord?](repeating: nil, count: Int(heap.samplerCapacity))
  }

  deinit {
    let c = vk.commands
    _ = unsafe c.vkDeviceWaitIdle!(device)
    destroyRetired(UInt64.max)
    for unsafe (_, cb) in unsafe pending {
      var b: VkCommandBuffer? = unsafe cb
      unsafe c.vkFreeCommandBuffers!(device, commandPool, 1, &b)
    }
    for p in pipelines.all { unsafe c.vkDestroyPipeline!(device, p.pipeline, nil) }
    for i in images.all { i.destroy(c, device) }
    for b in buffers.all { b.destroy(c, device) }
    for q in querySets.all { unsafe c.vkDestroyQueryPool!(device, q.pool, nil) }
    for case let s? in samplers { unsafe c.vkDestroySampler!(device, s.sampler, nil) }
    unsafe c.vkDestroySemaphore!(device, timeline, nil)
    unsafe c.vkDestroyPipelineLayout!(device, pipelineLayout, nil)
    heap.destroy(c, device)
    unsafe c.vkDestroyCommandPool!(device, commandPool, nil)
    unsafe c.vkDestroyDevice!(device, nil)
    unsafe c.vkDestroyInstance!(instance, nil)
  }

  /// Whether `device` has every extension in `names`.
  static func supports(_ c: VulkanCommands, _ device: VkPhysicalDevice, _ names: [StaticString]) -> Bool {
    var count: UInt32 = 0
    _ = unsafe c.vkEnumerateDeviceExtensionProperties!(device, nil, &count, nil)
    var props = [VkExtensionProperties](repeating: VkExtensionProperties(), count: Int(count))
    _ = unsafe c.vkEnumerateDeviceExtensionProperties!(device, nil, &count, &props)
    let have = props.prefix(Int(count)).map { p in
      withUnsafeBytes(of: p.extensionName) { unsafe Array($0.prefix { $0 != 0 }) }
    }
    return names.allSatisfy { n in
      let bytes = unsafe Array(UnsafeBufferPointer(start: n.utf8Start, count: n.utf8CodeUnitCount))
      return have.contains(bytes)
    }
  }

  // MARK: Queues and the timeline

  public var graphicsQueue: any GPUQueue { self }
  public var computeQueue: (any GPUQueue)? { nil }

  public var completed: UInt64 {
    var v: UInt64 = 0
    _ = unsafe vk.commands.vkGetSemaphoreCounterValue!(device, timeline, &v)
    return v
  }

  public func wait(_ value: UInt64) throws(GPUError) {
    // Every value is signalled by work already taken: one past the last would be waited for with no end.
    if value > rule.lastSignalled { throw .invalid("a wait for \(value), which nothing has signalled (\(rule.lastSignalled) is the last)") }
    let c = vk.commands
    var semaphore: VkSemaphore? = timeline
    var v = value
    let r: VkResult = withUnsafePointer(to: &semaphore) { sp in
      withUnsafePointer(to: &v) { vp in
        var info = unsafe VkSemaphoreWaitInfo()
        unsafe info.sType = VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO
        unsafe info.semaphoreCount = 1
        unsafe info.pSemaphores = unsafe sp
        unsafe info.pValues = unsafe vp
        return unsafe c.vkWaitSemaphores!(device, &info, UInt64.max)
      }
    }
    try vkCheck(r, "vkWaitSemaphores")
    reclaim()
  }

  public func wait(_ value: UInt64, timeoutNanoseconds: UInt64) throws(GPUError) -> Bool {
    if value > rule.lastSignalled { throw .invalid("a wait for \(value), which nothing has signalled (\(rule.lastSignalled) is the last)") }
    let c = vk.commands
    var semaphore: VkSemaphore? = timeline
    var v = value
    let r: VkResult = withUnsafePointer(to: &semaphore) { sp in
      withUnsafePointer(to: &v) { vp in
        var info = unsafe VkSemaphoreWaitInfo()
        unsafe info.sType = VK_STRUCTURE_TYPE_SEMAPHORE_WAIT_INFO
        unsafe info.semaphoreCount = 1
        unsafe info.pSemaphores = unsafe sp
        unsafe info.pValues = unsafe vp
        return unsafe c.vkWaitSemaphores!(device, &info, timeoutNanoseconds)
      }
    }
    if r == VK_TIMEOUT { return false }
    try vkCheck(r, "vkWaitSemaphores")
    reclaim()
    return true
  }

  /// Frees what the GPU is done with: command buffers, and what was freed.
  func reclaim() {
    let done = completed
    destroyRetired(done)
    unsafe pending.removeAll { p in
      guard unsafe p.value <= done else { return false }
      unsafe spare.append(p.commands)
      return true
    }
  }

  /// Something to destroy once the work submitted so far has finished.
  func retire(_ thing: Retired) {
    retired.append((rule.lastSignalled, thing))
    reclaim()
  }

  func destroyRetired(_ done: UInt64) {
    let c = vk.commands
    retired.removeAll { r in
      guard r.value <= done else { return false }
      switch r.thing {
      case .buffer(let b): b.destroy(c, device)
      case .image(let i): i.destroy(c, device)
      case .pipeline(let p): unsafe c.vkDestroyPipeline!(device, p.pipeline, nil)
      case .sampler(let s): unsafe c.vkDestroySampler!(device, s.sampler, nil)
      case .queries(let q): unsafe c.vkDestroyQueryPool!(device, q.pool, nil)
      }
      return true
    }
  }
}

/// Something freed, until the GPU is done with it.
@safe enum Retired {
  case buffer(BufferRecord)
  case image(ImageRecord)
  case pipeline(PipelineRecord)
  case sampler(SamplerRecord)
  case queries(QueryRecord)
}

/// Throws a Vulkan failure as a core error.
func vkCheck(_ r: VkResult, _ what: String) throws(GPUError) {
  if r == VK_ERROR_DEVICE_LOST { throw .lost }
  guard r == VK_SUCCESS else { throw .failed(what, code: r.rawValue) }
}
