// SPDX-License-Identifier: BSD-3-Clause

// Placed images on the Vulkan backend (gpucore(2), "Placed images"): the image is made LINEAR with no memory, its rows and
// layers are where the host's `vkGetImageSubresourceLayout` says, and `place` is `vkBindImageMemory` onto the memory of a
// buffer this device made. The host binds an image once, so an image is placed once.

import GPUCore
import Vulkan

extension VulkanDevice {
  func placedRecord(_ image: GPUImage) throws(GPUError) -> ImageRecord {
    guard let r = images[image.handle] else { throw .invalid("an image that isn't this device's") }
    guard r.placedNeeds != nil else { throw .invalid("an image that isn't placed") }
    return r
  }

  public func placedRequirements(_ image: GPUImage) throws(GPUError) -> PlacedRequirements {
    let needs = try placedRecord(image).placedNeeds!
    return PlacedRequirements(size: Int(needs.size), alignment: Int(needs.alignment))
  }

  public func placedLayout(_ image: GPUImage, aspect: ImageAspects, mip: UInt32, layer: UInt32) throws(GPUError) -> PlacedLayout {
    let r = try placedRecord(image)
    guard image.format.aspects.contains(aspect), mip < image.mipLevels, layer < image.layers else {
      throw .invalid("a subresource the image hasn't")
    }
    var sub = VkImageSubresource(aspectMask: vkAspects(aspect), mipLevel: mip, arrayLayer: layer)
    var out = VkSubresourceLayout()
    unsafe vk.commands.vkGetImageSubresourceLayout!(device, r.image, &sub, &out)
    return PlacedLayout(offset: Int(out.offset), size: Int(out.size), rowPitch: Int(out.rowPitch), arrayPitch: Int(out.arrayPitch),
                        depthPitch: Int(out.depthPitch))
  }

  public func place(_ image: GPUImage, in memory: GPUMemory, offset: Int) throws(GPUError) {
    let r = try placedRecord(image)
    guard r.placedIn == nil else { throw .invalid("a placed image placed twice") }
    guard let buffer = buffers[memory.handle], let mem = unsafe buffer.memory else { throw .invalid("memory that isn't this device's") }
    let needs = r.placedNeeds!
    guard needs.memoryTypeBits & (1 << buffer.memoryType) != 0 else {
      throw .unsupported("a placed image in memory of a type the host doesn't allow it")
    }
    guard offset >= 0, UInt64(offset) % max(needs.alignment, 1) == 0 else { throw .invalid("a placed image off its alignment") }
    guard offset <= memory.size, UInt64(memory.size - offset) >= needs.size else { throw .invalid("a placed image past its memory") }
    unsafe try vkCheck(vk.commands.vkBindImageMemory!(device, r.image, mem, VkDeviceSize(offset)), "vkBindImageMemory")
    r.placedIn = buffer
    place(r)
  }
}
