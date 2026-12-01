// SPDX-License-Identifier: BSD-3-Clause

// What the Vulkan CTS found the layer refusing or getting wrong: descriptor pool accounting, pipelines without a fragment
// stage or an attachment, aliasing images, and a pass that suspends and resumes.

import GPUCore
import Testing
import TDVulkan
@testable import VulkanCoreDriver
import VulkanLowering

extension VulkanCoreDriverTests {
  /// Allocates `count` sets of `layout` in one call.
  private func allocateSets(_ vk: VK, _ pool: VkDescriptorPool?, _ layout: VkDescriptorSetLayout?, count: Int) -> VkResult {
    let layouts = [VkDescriptorSetLayout?](repeating: layout, count: count)
    var out = [VkDescriptorSet?](repeating: nil, count: count)
    var info = VkDescriptorSetAllocateInfo()
    info.sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO
    info.descriptorPool = pool
    info.descriptorSetCount = UInt32(count)
    info.pSetLayouts = leak(layouts)
    return vk.fn("vkAllocateDescriptorSets", PFN_vkAllocateDescriptorSets.self)(vk.device, &info, &out)
  }

  @Test func aPoolHandsOutAllItsSetsInOneCallAndAgainAfterAReset() throws {
    let vk = VK()
    let layout = vk.setLayout([(0, VK_DESCRIPTOR_TYPE_SAMPLER, 1)])
    let pool = vk.descriptorPool(sets: 64, sizes: [(VK_DESCRIPTOR_TYPE_SAMPLER, 64)])
    // maxSets of them at once, as many times as the pool is reset.
    for _ in 0..<3 {
      #expect(allocateSets(vk, pool, layout, count: 64) == VK_SUCCESS)
      #expect(vk.fn("vkResetDescriptorPool", PFN_vkResetDescriptorPool.self)(vk.device, pool, 0) == VK_SUCCESS)
    }
    // One more than maxSets is the pool's memory that ran out, and the call gives back what it took.
    #expect(allocateSets(vk, pool, layout, count: 65) == VK_ERROR_OUT_OF_POOL_MEMORY)
    #expect(allocateSets(vk, pool, layout, count: 64) == VK_SUCCESS)
    #expect(allocateSets(vk, pool, layout, count: 1) == VK_ERROR_OUT_OF_POOL_MEMORY)
  }

  @Test func aPipelineWithoutAFragmentStageDrawsNothingInColour() throws {
    let vk = fullVK()
    let layout = vk.pipelineLayout([])
    var p = Pieces()
    p.stages = [VK_SHADER_STAGE_VERTEX_BIT]
    p.renderingColors = [VK_FORMAT_R8G8B8A8_UNORM]
    let (r, pipeline) = buildPipeline(vk, layout, nil, p)
    #expect(r == VK_SUCCESS && pipeline != nil)
    #expect(vk.gpu.graphicsPipelines.count == 1 && !vk.gpu.graphicsPipelines[0].fragment.isEmpty)
  }

  @Test func anImageMadeToAliasAnotherIsMadeLikeAnyOther() throws {
    let vk = fullVK()
    let (r, image) = vk.fullImage(VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM, 8, 8, usage: sampledUsage,
                                  flags: VK_IMAGE_CREATE_ALIAS_BIT.rawValue)
    #expect(r == VK_SUCCESS && image != nil)
  }

  @Test func aPassThatSuspendsStoresAndOneThatResumesLoads() throws {
    let vk = fullVK()
    let image = vk.fullImage(VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM, 8, 8, usage: colorUsage).1
    let view = vk.fullView(image, VK_IMAGE_VIEW_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM).1
    let pool = vk.commandPool()
    func record(flags: UInt32, load: VkAttachmentLoadOp, store: VkAttachmentStoreOp) -> VkCommandBuffer? {
      let cb = vk.commandBuffer(pool)
      vk.begin(cb)
      var color = VkRenderingAttachmentInfo()
      color.sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO
      color.imageView = view
      color.loadOp = load
      color.storeOp = store
      color.clearValue.color.float32 = (1, 0, 0, 1)
      var info = VkRenderingInfo()
      info.sType = VK_STRUCTURE_TYPE_RENDERING_INFO
      info.flags = flags
      info.renderArea = VkRect2D(offset: VkOffset2D(x: 0, y: 0), extent: VkExtent2D(width: 8, height: 8))
      info.layerCount = 1
      info.colorAttachmentCount = 1
      info.pColorAttachments = leak([color])
      vk.fn("vkCmdBeginRendering", PFN_vkCmdBeginRendering.self)(cb, &info)
      vk.fn("vkCmdEndRendering", PFN_vkCmdEndRendering.self)(cb)
      #expect(vk.end(cb) == VK_SUCCESS)
      return cb
    }
    let first = record(flags: VK_RENDERING_SUSPENDING_BIT.rawValue, load: VK_ATTACHMENT_LOAD_OP_CLEAR, store: VK_ATTACHMENT_STORE_OP_DONT_CARE)
    let second = record(flags: VK_RENDERING_RESUMING_BIT.rawValue, load: VK_ATTACHMENT_LOAD_OP_CLEAR, store: VK_ATTACHMENT_STORE_OP_STORE)
    #expect(vk.submit([first, second]) == VK_SUCCESS)
    guard case .beginRendering(let a) = vk.gpu.submitted[0].list.commands[0],
      case .beginRendering(let b) = vk.gpu.submitted[0].list.commands[2]
    else {
      Issue.record("no passes")
      return
    }
    #expect(a.colors[0].load == .clear(1, 0, 0, 1) && a.colors[0].store == .store)
    #expect(b.colors[0].load == .load && b.colors[0].store == .store)
  }

  @Test func aPassWithNoAttachmentIsBegunAndEndedWithoutTheCore() throws {
    let vk = fullVK()
    let pool = vk.commandPool()
    let cb = vk.commandBuffer(pool)
    vk.begin(cb)
    var info = VkRenderingInfo()
    info.sType = VK_STRUCTURE_TYPE_RENDERING_INFO
    info.renderArea = VkRect2D(offset: VkOffset2D(x: 0, y: 0), extent: VkExtent2D(width: 1, height: 1))
    info.layerCount = 1
    vk.fn("vkCmdBeginRendering", PFN_vkCmdBeginRendering.self)(cb, &info)
    vk.fn("vkCmdEndRendering", PFN_vkCmdEndRendering.self)(cb)
    #expect(vk.end(cb) == VK_SUCCESS)
    // The core has no pass to begin or end: its rules refuse a pass of no attachment, which Vulkan allows (the
    // granularity cases begin one only to ask the area's granularity).
    #expect(vk.submit([cb]) == VK_SUCCESS)
    #expect(vk.gpu.submitted[0].list.commands.isEmpty)
  }
}
