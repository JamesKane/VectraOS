// SPDX-License-Identifier: BSD-3-Clause

// How many of the driver's buffers a client holds at once: each is a Memory with a mapping of its own in the client, and a program
// can hold only so many mappings. An image and a client's memory cost one or two each for as long as they live, and
// a frame loop adds none as it runs.

import GPUCore
import MaliFakeTransport
import ShaderTestKit
import Testing

@testable import GPUCoreMali

@Suite struct LiveBufferTests {
  @Test func aFrameLoopHoldsNoMoreBuffersAsItRuns() throws {
    let t = FakeTransport()
    let gpu = try MaliDevice(transport: t)
    gpu.spinsForCompletion = false
    func live() -> Int { t.created - t.destroyed }
    let atStart = live()
    let memory = try gpu.allocate(.upload, bytes: 4096)
    let oneMemory = live() - atStart
    let small = try gpu.allocate(.upload, bytes: 16)
    let twoMemories = live() - atStart
    let image = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .renderTarget | .sampled))
    let oneTarget = live() - atStart - twoMemories
    let texture = try gpu.makeImage(ImageDescriptor(format: .rgba8, width: 64, height: 64, usage: .sampled | .copyDestination))
    let oneTexture = live() - atStart - twoMemories - oneTarget
    let pipeline = try trianglePipeline(gpu)
    let onePipeline = live() - atStart - twoMemories - oneTarget - oneTexture
    // The first brings the zeros that follow every buffer.
    #expect(oneMemory == 2 && twoMemories == 3)
    // A target has a second beside its pixels.
    #expect(oneTexture == 1 && oneTarget == 2)
    var after: [Int] = []
    for n in 1...64 {
      var list = GPUCommandList()
      list.render(RenderingInfo(colors: [Attachment(image: image, load: .clear(0, 0, 0, 1))])) { r in
        r.draw(pipeline, root: memory.address, vertices: 3)
      }
      try gpu.run(list, signal: UInt64(n))
      after.append(live())
    }
    #expect(after.last == after[7], "64 frames hold \(after)")
    print("live buffers: a device \(atStart), a memory \(oneMemory), a texture \(oneTexture), a target \(oneTarget), a pipeline \(onePipeline), frames \(after[0]) then \(after[63])")
    gpu.free(memory)
    gpu.free(small)
    gpu.destroy(image)
    gpu.destroy(texture)
    #expect(live() == after[63] - 5)
  }
}
