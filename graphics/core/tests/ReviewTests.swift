// SPDX-License-Identifier: BSD-3-Clause

// Failing checks of the graphics review's findings in the core's rules (docs/review.md). Each states what gpucore(2)
// says, and fails until the rule does it.

import Testing

@testable import GPUCore

@Suite struct ReviewViewportTests {
  @Test func theSingularViewportAndScissorAreHeldToTheRulesOfThePlural() throws {
    let gpu = fullDevice()
    let target = try image(gpu, usage: .renderTarget)
    func pass(_ body: (inout GPUCommandList) -> Void) -> String {
      var list = GPUCommandList()
      list.render(colorPass(target)) { body(&$0) }
      return verdict(list)
    }
    #expect(pass { $0.setViewports([Viewport(width: 0, height: 16)]) } == "invalid")
    #expect(pass { $0.setViewport(x: 0, y: 0, width: 0, height: 16) } == "invalid")
    #expect(pass { $0.setViewport(x: 0, y: 0, width: .nan, height: 16) } == "invalid")
    #expect(pass { $0.setScissors([RenderArea(x: -1, y: 0, width: 4, height: 4)]) } == "invalid")
    #expect(pass { $0.setScissor(x: -1, y: 0, width: 4, height: 4) } == "invalid")
  }
}

@Suite struct ReviewIndirectTests {
  @Test func indirectArgumentsAreAlignedForEveryIndirectCommand() throws {
    let gpu = fullDevice()
    let target = try image(gpu, usage: .renderTarget)
    let draw = try graphicsPipeline(gpu)
    let compute = try gpu.makeComputePipeline(spirv: module)
    let args = try gpu.allocate(.upload, bytes: 256)
    func pass(_ body: (inout GPUCommandList) -> Void) -> String {
      var list = GPUCommandList()
      list.render(colorPass(target)) { body(&$0) }
      return verdict(list)
    }
    var dispatch = GPUCommandList()
    dispatch.dispatchIndirect(compute, root: 0, arguments: args, offset: 2)
    #expect(verdict(dispatch) == "invalid")
    #expect(pass { $0.drawIndirect(draw, root: 0, arguments: args, offset: 2) } == "invalid")
    #expect(pass { $0.drawIndirect(draw, root: 0, arguments: args, drawCount: 2, stride: 18) } == "invalid")
    #expect(pass { $0.drawIndexedIndirect(draw, root: 0, indices: args, indexType: .uint32, arguments: args, offset: 2) } == "invalid")
  }

  @Test func indicesLieInsideTheirMemoryAndOnAnIndex() throws {
    let gpu = fullDevice()
    let target = try image(gpu, usage: .renderTarget)
    let draw = try graphicsPipeline(gpu)
    let args = try gpu.allocate(.upload, bytes: 256)
    let indices = try gpu.allocate(.upload, bytes: 64)
    func pass(_ body: (inout GPUCommandList) -> Void) -> String {
      var list = GPUCommandList()
      list.render(colorPass(target)) { body(&$0) }
      return verdict(list)
    }
    #expect(pass { $0.drawIndexedIndirect(draw, root: 0, indices: indices, indexOffset: 4096, indexType: .uint16, arguments: args) }
      == "invalid")
    #expect(pass { $0.drawIndexedIndirect(draw, root: 0, indices: indices, indexOffset: -2, indexType: .uint16, arguments: args) }
      == "invalid")
    #expect(pass { $0.drawIndexed(draw, root: 0, indices: indices, indexOffset: 1, indexType: .uint32, count: 3) } == "invalid")
  }
}

@Suite struct ReviewSparseTests {
  /// `SparseBindings.validate` refuses sparse memory bound into a buffer or an opaque range, and not into blocks.
  @Test func sparseMemoryIsNotBoundIntoAnImagesBlocks() throws {
    let limits = FakeDevice.fullLimits()
    let memory = unsafe GPUMemory(handle: 9, address: 0x1000, pointer: nil, size: 65536, intent: .device, sparse: .binding)
    let image = GPUImage(handle: 7, descriptor: ImageDescriptor(format: .rgba8, width: 256, height: 256, usage: .sampled,
                                                                sparse: .binding | .residency))
    let bind = SparseImageBind(image: image, extent: Extent3D(width: 128, height: 128), memory: memory)
    #expect(verdict(SparseBindings(images: [bind]).validate(limits: limits)) == "invalid")
  }
}
