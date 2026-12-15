// SPDX-License-Identifier: BSD-3-Clause

// Component review of the Vulkan backend (docs/review.md): findings in what `validate` lets through that
// `VulkanDevice.submit`'s replay (graphics/core/vulkan/Replay.swift) can't carry out. The backend has no host
// test target (it needs a Vulkan loader), so the check is on the contract's side: what the replay needs, a list
// must be refused for. They fail on purpose until the rule or the replay changes.

import Testing

@testable import GPUCore

@Suite struct VulkanReplayReviewTests {
  /// Replay.swift `.writeTimestamp`: emits vkCmdResetQueryPool before the timestamp, and Vulkan allows a reset
  /// only outside a render pass instance. Rules.swift's `.writeTimestamp` has no `pass != nil` arm, so a list with
  /// a timestamp between beginRendering and endRendering validates and replays an invalid command stream (on the
  /// host's validation layers a failed VUID; on a driver, undefined).
  @Test func aTimestampInsideAPassCannotBeReplayedSoItIsRefused() throws {
    let gpu = FakeDevice()
    let image = try target(gpu)
    let stamps = try gpu.makeQuerySet(.timestamp, count: 1)
    var list = GPUCommandList()
    list.beginRendering(RenderingInfo(colors: [Attachment(image: image, load: .dontCare)]))
    list.writeTimestamp(stamps, index: 0)
    list.endRendering()
    #expect(list.validate(features: gpu.limits.features) != nil)
  }

  /// Replay.swift `replay`: queries to be counted are reset once, at the top of the list, for each `.beginQuery`
  /// it finds. A list that begins the same query twice (two passes, both counting into index 0) resets it once,
  /// and its second begin runs on a query that has ended and not been reset (a VUID failure; undefined results).
  /// Rules.swift `query` has no check that a query begins once in a list. Expected: refused, or reset before each.
  @Test func aQueryBegunTwiceInOneListIsRefusedSinceTheReplayResetsItOnce() throws {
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
    #expect(list.validate(features: gpu.limits.features) != nil)
  }
}
