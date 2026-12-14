// SPDX-License-Identifier: BSD-3-Clause

// Component review, graphics batch 2: a failing check for each finding (docs/review.md). Each check states what
// valid use should get. The ones that trap run only with REVIEW_TRAPS set.

#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif
import GPUCore
import Testing
import TDVulkan
@testable import VulkanCoreDriver

/// A second VkDevice of `vk`'s instance, and its queue.
private func secondDevice(_ vk: VK) -> (VkDevice?, VkQueue?) {
  var q = VkDeviceQueueCreateInfo()
  q.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO
  q.queueCount = 1
  var priority: Float = 1
  var device: VkDevice?
  var queue: VkQueue?
  withUnsafePointer(to: &priority) { p in
    q.pQueuePriorities = p
    withUnsafePointer(to: &q) { qp in
      var d = VkDeviceCreateInfo()
      d.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO
      d.queueCreateInfoCount = 1
      d.pQueueCreateInfos = qp
      let r = vk.fn("vkCreateDevice", PFN_vkCreateDevice.self)(vk.physical, &d, nil, &device)
      precondition(r == VK_SUCCESS)
    }
  }
  vk.fn("vkGetDeviceQueue", PFN_vkGetDeviceQueue.self)(device, 0, 0, &queue)
  return (device, queue)
}

private func emptySubmit(_ vk: VK, _ queue: VkQueue?) -> VkResult {
  var info = VkSubmitInfo()
  info.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO
  return vk.fn("vkQueueSubmit", PFN_vkQueueSubmit.self)(queue, 1, &info, nil)
}

extension VulkanCoreDriverTests {
  @Test func reviewTwoDevicesBothSubmit() {
    let vk = VK()
    vk.gpu.autoComplete = false
    let (_, other) = secondDevice(vk)
    #expect(emptySubmit(vk, vk.queue) == VK_SUCCESS)
    #expect(emptySubmit(vk, vk.queue) == VK_SUCCESS)
    #expect(emptySubmit(vk, other) == VK_SUCCESS, "a second device of the instance, while the first has work pending")
  }

  /// The devices share one core device and so one heap: each sampler takes its slot at vkCreateSampler.
  @Test func reviewTwoDevicesDoNotShareSamplerSlots() {
    let vk = VK()
    let (other, _) = secondDevice(vk)
    let mine = vk.sampler()
    var info = VkSamplerCreateInfo()
    info.sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO
    info.magFilter = VK_FILTER_LINEAR
    info.minFilter = VK_FILTER_LINEAR
    var theirs: VkSampler?
    #expect(vk.fn("vkCreateSampler", PFN_vkCreateSampler.self)(other, &info, nil, &theirs) == VK_SUCCESS)
    let a = Handle.get(mine, SamplerObject.self)!.slot
    let b = Handle.get(theirs, SamplerObject.self)!.slot
    #expect(a != b, "both devices' samplers are slot \(a) of one heap")
  }

  @Test func reviewTimelinePointsArePruned() {
    let vk = VK()
    let s = vk.semaphore(timeline: 0)
    for v in 1...1000 { #expect(vk.submit([], signal: [s], signalValues: [UInt64(v)]) == VK_SUCCESS) }
    #expect(vk.counter(s) == 1000)
    let o = Handle.get(s, SemaphoreObject.self)!
    #expect(o.points.count < 100, "\(o.points.count) points kept after all were reached")
  }

  @Test func reviewFailedSubmitKeepsBinarySemaphore() {
    let vk = VK()
    let s = vk.semaphore()
    #expect(vk.submit([], signal: [s]) == VK_SUCCESS)
    (vk.gpu.graphicsQueue as! FakeQueue).failNext = .outOfMemory("review")
    #expect(vk.submit([], wait: [s]) != VK_SUCCESS)
    let o = Handle.get(s, SemaphoreObject.self)!
    #expect(o.value != 0, "a submission that failed took the semaphore's signal")
  }

  @Test func reviewVertexAttributeStageKeepsTheVertexDependency() {
    let vk = VK()
    let pool = vk.commandPool()
    let cb = vk.commandBuffer(pool)
    vk.begin(cb)
    var b = VkMemoryBarrier2()
    b.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER_2
    b.srcStageMask = VkPipelineStageFlags2(0x800)
    b.dstStageMask = VkPipelineStageFlags2(VK_PIPELINE_STAGE_2_VERTEX_ATTRIBUTE_INPUT_BIT | 0x80)
    withUnsafePointer(to: &b) { bp in
      var d = VkDependencyInfo()
      d.sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO
      d.memoryBarrierCount = 1
      d.pMemoryBarriers = bp
      vk.fn("vkCmdPipelineBarrier2", PFN_vkCmdPipelineBarrier2.self)(cb, &d)
    }
    #expect(vk.end(cb) == VK_SUCCESS)
    #expect(vk.submit([cb]) == VK_SUCCESS)
    var seen = false
    for c in vk.gpu.submitted.last!.list.commands {
      if case .barrier(_, let to) = c {
        seen = true
        #expect(to.rawValue & PipelineStages.vertex.rawValue != 0, "destination stages \(to.rawValue) lack the vertex stage")
      }
    }
    #expect(seen)
  }

  @Test func reviewUnusedColourReferenceInARenderPass() {
    let vk = VK()
    var reference = VkAttachmentReference(attachment: ~0, layout: VK_IMAGE_LAYOUT_UNDEFINED)
    var pass: VkRenderPass?
    var r = VK_SUCCESS
    withUnsafePointer(to: &reference) { rp in
      var subpass = VkSubpassDescription()
      subpass.colorAttachmentCount = 1
      subpass.pColorAttachments = rp
      withUnsafePointer(to: &subpass) { sp in
        var info = VkRenderPassCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO
        info.subpassCount = 1
        info.pSubpasses = sp
        r = vk.fn("vkCreateRenderPass", PFN_vkCreateRenderPass.self)(vk.device, &info, nil, &pass)
      }
    }
    #expect(r == VK_SUCCESS, "VK_ATTACHMENT_UNUSED is a valid colour reference: \(r)")
  }

  @Test func reviewDynamicRenderingWithANullView() {
    let vk = VK()
    let pool = vk.commandPool()
    let cb = vk.commandBuffer(pool)
    vk.begin(cb)
    var a = VkRenderingAttachmentInfo()
    a.sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO
    a.imageView = nil
    withUnsafePointer(to: &a) { ap in
      var info = VkRenderingInfo()
      info.sType = VK_STRUCTURE_TYPE_RENDERING_INFO
      info.renderArea = VkRect2D(offset: VkOffset2D(x: 0, y: 0), extent: VkExtent2D(width: 4, height: 4))
      info.layerCount = 1
      info.colorAttachmentCount = 1
      info.pColorAttachments = ap
      vk.fn("vkCmdBeginRendering", PFN_vkCmdBeginRendering.self)(cb, &info)
      vk.fn("vkCmdEndRendering", PFN_vkCmdEndRendering.self)(cb)
    }
    let r = vk.end(cb)
    #expect(r == VK_SUCCESS, "a null imageView is an unused attachment: \(r) \(vk.messages)")
  }

  @Test func reviewLinearTilingIsNotAdvertisedUnbacked() {
    let vk = VK()
    var p = VkFormatProperties()
    vk.fn("vkGetPhysicalDeviceFormatProperties", PFN_vkGetPhysicalDeviceFormatProperties.self)(vk.physical, VK_FORMAT_R8G8B8A8_UNORM, &p)
    // Nothing connects a linear image to the memory bound to it: what the host writes there never reaches the image.
    #expect(p.linearTilingFeatures == 0, "linear features \(p.linearTilingFeatures) with no linear images")
  }

  @Test func reviewPrivateDataOfANewObjectIsZero() {
    let vk = VK()
    var info = VkPrivateDataSlotCreateInfo()
    info.sType = VK_STRUCTURE_TYPE_PRIVATE_DATA_SLOT_CREATE_INFO
    var slot: VkPrivateDataSlot?
    #expect(vk.fn("vkCreatePrivateDataSlot", PFN_vkCreatePrivateDataSlot.self)(vk.device, &info, nil, &slot) == VK_SUCCESS)
    let memory = vk.allocate(MemoryTypes.upload, 4096)
    let set = vk.fn("vkSetPrivateData", PFN_vkSetPrivateData.self)
    let get = vk.fn("vkGetPrivateData", PFN_vkGetPrivateData.self)
    let destroy = vk.fn("vkDestroyBuffer", PFN_vkDestroyBuffer.self)
    var reused = 0
    var stale = 0
    for _ in 0..<50 {
      let a = vk.buffer(64, usage: VK_BUFFER_USAGE_STORAGE_BUFFER_BIT.rawValue, in: memory)
      let h = UInt64(UInt(bitPattern: a!))
      var v: UInt64 = 0
      get(vk.device, VK_OBJECT_TYPE_BUFFER, h, slot, &v)
      if v != 0 { stale += 1 }
      _ = set(vk.device, VK_OBJECT_TYPE_BUFFER, h, slot, 7)
      destroy(vk.device, a, nil)
      let b = vk.buffer(64, usage: VK_BUFFER_USAGE_STORAGE_BUFFER_BIT.rawValue, in: memory)
      if UInt64(UInt(bitPattern: b!)) == h {
        reused += 1
        get(vk.device, VK_OBJECT_TYPE_BUFFER, h, slot, &v)
        if v != 0 { stale += 1 }
      }
      destroy(vk.device, b, nil)
    }
    // Without a reused handle the check says nothing.
    #expect(reused > 0)
    #expect(stale == 0, "\(stale) new objects read an old one's private data (\(reused) handles reused)")
  }

  /// A wait for a value nothing has signalled yet looks again until it is, not only once.
  @Test func reviewWaitBeforeSignalKeepsLooking() {
    let vk = VK()
    let d = Handle.get(vk.device, DeviceObject.self)!
    var looks = 0
    let r = waitForValues(d, {
      looks += 1
      return looks < 3 ? [nil] : [0]
    }, all: true, timeout: .max)
    #expect(r == VK_SUCCESS && looks == 3)
  }

  @Test func reviewSecondaryKeepsAnUnusedFormatsPlace() {
    let vk = VK()
    let pool = vk.commandPool()
    var allocate = VkCommandBufferAllocateInfo()
    allocate.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO
    allocate.commandPool = pool
    allocate.level = VK_COMMAND_BUFFER_LEVEL_SECONDARY
    allocate.commandBufferCount = 1
    var cb: VkCommandBuffer?
    #expect(vk.fn("vkAllocateCommandBuffers", PFN_vkAllocateCommandBuffers.self)(vk.device, &allocate, &cb) == VK_SUCCESS)
    let formats = [VK_FORMAT_UNDEFINED, VK_FORMAT_R8G8B8A8_UINT]
    formats.withUnsafeBufferPointer { f in
      var rendering = VkCommandBufferInheritanceRenderingInfo()
      rendering.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_INHERITANCE_RENDERING_INFO
      rendering.colorAttachmentCount = 2
      rendering.pColorAttachmentFormats = f.baseAddress
      withUnsafePointer(to: &rendering) { r in
        var inherit = VkCommandBufferInheritanceInfo()
        inherit.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_INHERITANCE_INFO
        inherit.pNext = UnsafeRawPointer(r)
        withUnsafePointer(to: &inherit) { i in
          var begin = VkCommandBufferBeginInfo()
          begin.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO
          begin.flags = VK_COMMAND_BUFFER_USAGE_RENDER_PASS_CONTINUE_BIT.rawValue
          begin.pInheritanceInfo = i
          #expect(vk.fn("vkBeginCommandBuffer", PFN_vkBeginCommandBuffer.self)(cb, &begin) == VK_SUCCESS)
        }
      }
    }
    let o = Handle.get(cb, CommandBufferObject.self)!
    #expect(o.passColorFormats == [nil, .rgba8uint])
    #expect(vk.end(cb) == VK_SUCCESS)
  }

  @Test func reviewMultiviewQueryTakesAnIndexForEachView() {
    let vk = VK()
    var info = VkQueryPoolCreateInfo()
    info.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO
    info.queryType = VK_QUERY_TYPE_TIMESTAMP
    info.queryCount = 4
    var pool: VkQueryPool?
    #expect(vk.fn("vkCreateQueryPool", PFN_vkCreateQueryPool.self)(vk.device, &info, nil, &pool) == VK_SUCCESS)
    let cb = vk.commandBuffer(vk.commandPool())
    vk.begin(cb)
    let o = Handle.get(cb, CommandBufferObject.self)!
    o.passViewMask = 0b11
    vk.fn("vkCmdWriteTimestamp", PFN_vkCmdWriteTimestamp.self)(cb, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, pool, 0)
    o.passViewMask = 0
    #expect(vk.end(cb) == VK_SUCCESS)
    #expect(vk.submit([cb]) == VK_SUCCESS)
    let q = Handle.get(pool, QueryPoolObject.self)!
    #expect(q.isAvailable(0) && q.isAvailable(1) && !q.isAvailable(2))
  }

  // Run alone: REVIEW_TRAPS=1 swift test --filter reviewIgnoredSampler. It traps the process.
  @Test(.enabled(if: getenv("REVIEW_TRAPS") != nil)) func reviewIgnoredSamplerIsNotRead() {
    let vk = VK()
    let image = vk.image(usage: VK_IMAGE_USAGE_SAMPLED_BIT.rawValue)
    let view = vk.view(image)
    let layout = vk.setLayout([(0, VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1)])
    let pool = vk.descriptorPool(sets: 1, sizes: [(VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE, 1)])
    let (_, set) = vk.allocateSet(pool, layout)
    // `sampler` is ignored for a sampled image, so it may be anything.
    vk.writeImages(set, binding: 0, type: VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE,
                   [VkDescriptorImageInfo(sampler: OpaquePointer(bitPattern: 0x10), imageView: view,
                                          imageLayout: VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL)])
  }
}
