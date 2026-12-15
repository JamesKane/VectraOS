// SPDX-License-Identifier: BSD-3-Clause

// What the Vulkan backend's replay (graphics/core/vulkan/Replay.swift) needs of a list, checked on the contract's
// side: the backend has no host test target (it needs a Vulkan loader). The replay resets a query before each use,
// and Vulkan allows a reset only outside a render pass instance, so it resets a pass's queries before the pass
// begins and one used outside a pass just before its use. That carries every list the rules let through but one
// that uses the same query twice inside one pass, which the rules refuse.

import Testing

@testable import GPUCore

@Suite struct VulkanReplayReviewTests {
  /// A timestamp inside a pass is valid Vulkan (its reset is hoisted before the pass).
  @Test func aTimestampInsideAPassIsAccepted() throws {
    let gpu = FakeDevice()
    let image = try target(gpu)
    let stamps = try gpu.makeQuerySet(.timestamp, count: 1)
    var list = GPUCommandList()
    list.beginRendering(RenderingInfo(colors: [Attachment(image: image, load: .dontCare)]))
    list.writeTimestamp(stamps, index: 0)
    list.endRendering()
    #expect(list.validate(features: gpu.limits.features) == nil)
  }

  /// One pass can't use one query twice: a single reset before the pass would leave the second use on a query that
  /// has been written.
  @Test func aQueryUsedTwiceInOnePassIsRefused() throws {
    let gpu = FakeDevice()
    let image = try target(gpu)
    let counts = try gpu.makeQuerySet(.occlusion, count: 1)
    var list = GPUCommandList()
    list.render(RenderingInfo(colors: [Attachment(image: image, load: .dontCare)])) { r in
      r.beginQuery(counts, index: 0)
      r.endQuery(counts, index: 0)
      r.beginQuery(counts, index: 0)
      r.endQuery(counts, index: 0)
    }
    #expect(list.validate(features: gpu.limits.features) != nil)
  }

  /// Two passes using one query are fine: each pass's queries are reset before it.
  @Test func aQueryBegunInTwoPassesIsAccepted() throws {
    let gpu = FakeDevice()
    let image = try target(gpu)
    let counts = try gpu.makeQuerySet(.occlusion, count: 1)
    var list = GPUCommandList()
    for _ in 0..<2 {
      list.render(RenderingInfo(colors: [Attachment(image: image, load: .dontCare)])) { r in
        r.beginQuery(counts, index: 0)
        r.endQuery(counts, index: 0)
      }
    }
    #expect(list.validate(features: gpu.limits.features) == nil)
  }
}
