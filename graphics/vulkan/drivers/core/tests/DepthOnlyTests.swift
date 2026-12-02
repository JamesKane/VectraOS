// SPDX-License-Identifier: BSD-3-Clause

// Pipelines for depth alone and for no attachment, and the 8-bit vertex formats.

import GPUCore
import Testing
import TDVulkan
@testable import VulkanCoreDriver
import VulkanLowering

extension VulkanCoreDriverTests {
  @Test func aPipelineForDepthAloneIsTheCoresWithNoColourFormat() throws {
    let vk = fullVK()
    let layout = vk.pipelineLayout([])
    var p = Pieces()
    p.stages = [VK_SHADER_STAGE_VERTEX_BIT]
    p.depthFormat = VK_FORMAT_D32_SFLOAT
    let (r, pipeline) = buildPipeline(vk, layout, nil, p)
    #expect(r == VK_SUCCESS && pipeline != nil)
    let made = vk.gpu.graphicsPipelines
    #expect(made.count == 1 && made[0].colorFormats.isEmpty && made[0].depthStencilFormat != nil)
  }

  @Test func aPipelineOfNeitherAPassNorDynamicRenderingsFormatsRendersToNothing() throws {
    let vk = fullVK()
    let layout = vk.pipelineLayout([])
    var p = Pieces()
    p.stages = [VK_SHADER_STAGE_VERTEX_BIT]
    let (r, pipeline) = buildPipeline(vk, layout, nil, p)
    #expect(r == VK_SUCCESS && pipeline != nil)
  }

  @Test func aDeviceHasMoreViewsThanHeapSlotsAndATextureTakesItsSlotAtItsFirstDescriptor() throws {
    let vk = fullVK()
    let image = vk.fullImage(VK_IMAGE_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM, 8, 8, usage: VK_IMAGE_USAGE_SAMPLED_BIT.rawValue).1
    let slots = Int(vk.gpu.limits.heapTextures)
    var views: [ImageViewObject] = []
    for _ in 0..<(slots + 8) {
      let v = vk.fullView(image, VK_IMAGE_VIEW_TYPE_2D, VK_FORMAT_R8G8B8A8_UNORM)
      #expect(v.0 == VK_SUCCESS)
      views.append(Handle.get(v.1, ImageViewObject.self)!)
    }
    // None holds a slot yet; the first `slots` that are written to a descriptor do, and the rest find the heap full.
    #expect(views.allSatisfy { $0.textureSlot == nil })
    var got = 0
    for v in views where v.heapTexture() != nil { got += 1 }
    #expect(got == slots)
    // A slot is the view's own for good, and goes back with the view.
    #expect(views[0].heapTexture() == views[0].textureSlot)
    releaseViewSlots(views[0].image.device, views[0])
    #expect(views[slots].heapTexture() != nil)
  }

  @Test func imagesMadeAlikeAndBoundToOnePlaceShareTheirTexels() throws {
    let vk = VK()
    let usage = VK_IMAGE_USAGE_TRANSFER_SRC_BIT.rawValue | VK_IMAGE_USAGE_TRANSFER_DST_BIT.rawValue
    let a = vk.image(usage: usage)
    let b = vk.image(usage: usage)
    let other = vk.image(VK_FORMAT_R8G8B8A8_UNORM, 8, 8, usage: usage)
    let memory = vk.allocate(MemoryTypes.device, 4096)
    let bind = vk.fn("vkBindImageMemory", PFN_vkBindImageMemory.self)
    #expect(bind(vk.device, a, memory, 0) == VK_SUCCESS)
    #expect(bind(vk.device, b, memory, 0) == VK_SUCCESS)
    let ia = Handle.get(a, ImageObject.self)!, ib = Handle.get(b, ImageObject.self)!
    #expect(ia.image == ib.image)
    // Another size, or another place, is another image.
    #expect(bind(vk.device, other, memory, 0) == VK_SUCCESS)
    #expect(Handle.get(other, ImageObject.self)!.image != ia.image)
    let third = vk.image(usage: usage)
    #expect(bind(vk.device, third, memory, 256) == VK_SUCCESS)
    #expect(Handle.get(third, ImageObject.self)!.image != ia.image)
    // The core's image goes with the last that holds it.
    let destroy = vk.fn("vkDestroyImage", PFN_vkDestroyImage.self)
    let before = vk.gpu.destroyedImages.count
    destroy(vk.device, a, nil)
    #expect(vk.gpu.destroyedImages.count == before)
    destroy(vk.device, b, nil)
    #expect(vk.gpu.destroyedImages.count == before + 1 && vk.gpu.destroyedImages.last == ia.image.handle)
  }

  @Test func eightBitVertexFormatsOfEveryNumericKindAreVertexFormats() throws {
    #expect(vertexFormat(VK_FORMAT_R8G8B8A8_UINT) == .byteComponents(4, .uint))
    #expect(vertexFormat(VK_FORMAT_R8G8B8A8_SINT) == .byteComponents(4, .sint))
    #expect(vertexFormat(VK_FORMAT_R8G8B8A8_SNORM) == .byteComponents(4, .snorm))
    #expect(vertexFormat(VK_FORMAT_R8G8_USCALED) == .byteComponents(2, .uscaled))
    #expect(vertexFormat(VK_FORMAT_R8_SSCALED) == .byteComponents(1, .sscaled))
    #expect(vertexFormat(VK_FORMAT_R8G8B8_UINT) == .byteComponents(3, .uint))
    // SRGB is not a vertex format, and nor is the swapped order.
    #expect(vertexFormat(VK_FORMAT_R8G8B8A8_SRGB) == nil)
    #expect(vertexFormat(VK_FORMAT_B8G8R8A8_UNORM) == nil)
  }
}
