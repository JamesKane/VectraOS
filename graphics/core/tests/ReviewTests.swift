// SPDX-License-Identifier: BSD-3-Clause

// What the graphics review found the core's rules missed (docs/review.md), each a check of what gpucore(2) says.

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
  /// Blocks refuse sparse memory, as buffer and opaque binds do.
  @Test func sparseMemoryIsNotBoundIntoAnImagesBlocks() throws {
    let limits = FakeDevice.fullLimits()
    let memory = unsafe GPUMemory(handle: 9, address: 0x1000, pointer: nil, size: 65536, intent: .device, sparse: .binding)
    let image = GPUImage(handle: 7, descriptor: ImageDescriptor(format: .rgba8, width: 256, height: 256, usage: .sampled,
                                                                sparse: .binding | .residency))
    let bind = SparseImageBind(image: image, extent: Extent3D(width: 128, height: 128), memory: memory)
    #expect(verdict(SparseBindings(images: [bind]).validate(limits: limits)) == "invalid")
  }

  @Test func aBlockBindReadsAPageForEachBlockItsBoxTouches() {
    let image = GPUImage(handle: 7, descriptor: ImageDescriptor(format: .rgba8, width: 512, height: 512, usage: .sampled,
                                                                sparse: .binding | .residency))
    let shape = Extent3D(width: 128, height: 128)
    let whole = SparseImageBind(image: image, extent: Extent3D(width: 256, height: 128), memory: nil)
    let ragged = SparseImageBind(image: image, extent: Extent3D(width: 129, height: 129), memory: nil)
    #expect(whole.memoryBytes(blockShape: shape, page: 65536) == 2 * 65536)
    #expect(ragged.memoryBytes(blockShape: shape, page: 65536) == 4 * 65536)
  }
}

/// A SPIR-V module that declares constant `id` as a `bits`-bit integer: the header, the decoration, the type and the
/// constant.
private func specModule(id: UInt32, bits: UInt32) -> [UInt8] {
  var words: [UInt32] = [0x0723_0203, 0x0001_0600, 0, 8, 0]
  words += [4 << 16 | 71, 2, 1, id]  // OpDecorate %2 SpecId id
  words += [4 << 16 | 21, 1, bits, 0]  // %1 = OpTypeInt bits 0
  words += bits > 32 ? [5 << 16 | 50, 1, 2, 0, 0] : [4 << 16 | 50, 1, 2, 0]  // %2 = OpSpecConstant %1 0
  return words.flatMap { w in (0..<4).map { UInt8(truncatingIfNeeded: w >> (8 * $0)) } }
}

@Suite struct ReviewSpecializationTests {
  @Test func aConstantIsGivenInTheSizeItsModuleDeclares() throws {
    let gpu = fullDevice()
    func make(_ bits: UInt32, _ k: SpecializationConstant) -> String {
      do throws(GPUError) {
        _ = try gpu.makeComputePipeline(spirv: specModule(id: 3, bits: bits), specialization: [k])
        return "ok"
      } catch {
        return verdict(error)
      }
    }
    // A 64-bit constant of a small value is still 64 bits.
    #expect(make(64, SpecializationConstant(id: 3, uint64: 1)) == "ok")
    #expect(make(64, SpecializationConstant(id: 3, uint32: 1)) == "invalid")
    #expect(make(32, SpecializationConstant(id: 3, uint64: 1)) == "invalid")
    #expect(make(16, SpecializationConstant(id: 3, int16: -1)) == "ok")
    #expect(make(8, SpecializationConstant(id: 3, bool: true)) == "invalid")
    // Another stage's id says nothing here.
    #expect(make(32, SpecializationConstant(id: 4, uint64: 1)) == "ok")
  }
}
