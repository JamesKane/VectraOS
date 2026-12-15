// SPDX-License-Identifier: BSD-3-Clause

// Component review, graphics batch 2: a failing check for each lowering finding.

import ShaderCompiler
import ShaderTestKit
import Testing
import VulkanLowering

@Suite struct ReviewLoweringTests {
  /// `component = 2` of a location is its third component.
  @Test func reviewVertexInputComponent() throws {
    let layout = LoweringLayout(vertexBindings: [VertexBinding(binding: 0, stride: 16)],
                                vertexAttributes: [VertexAttribute(location: 0, binding: 0, format: .rgba32Float, offset: 0)])
    let words = try lowered("component.vert", stage: .vertex, layout: layout)
    for (name, ir) in try compile(words) {
      var position = 0
      for (n, o) in ir.outputs.enumerated() where o.builtin == 0 { position = n }
      let machine = Machine(ir)
      var mem = FakeMemory(machine)
      let buffer = mem.place(f32(1, 2, 3, 4))
      machine.push = le(mem.root(vertexBuffers: [buffer]), bytes: 8)
      try machine.dispatch(groups: (1, 1, 1))
      let p = try #require(machine.stageOutputs[position], "\(name)").map { Float(bitPattern: UInt32(truncatingIfNeeded: $0)) }
      #expect(p == [1, 3, 0, 1], "\(name): \(p)")
    }
  }

  /// With robust images, the coordinate checked is the one fetched: the program's plus its offset. As it is, p = (-1, 0)
  /// with an offset of (1, 0) is texel (0, 0), and reads zero because -1 is past the size.
  @Test func reviewRobustFetchChecksTheOffsetCoordinate() throws {
    var layout = LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .combinedImageSampler)])])
    layout.robustImages = true
    let words = try lowered("fetchoffset.frag", stage: .fragment, layout: layout)
    // OpImageFetch: type, id, image, coordinate, the operands' mask (Lod 2, ConstOffset 8), then the operands.
    let fetch = try #require(instructions(words, op: 95).first)
    guard fetch.count == 7, fetch[4] == 0xA else { return }  // the offset is folded into the coordinate
    let offset = fetch[6]
    // A check that sees the offset reads it somewhere besides the fetch (the body's instructions: a result type, an id, operands).
    let reads = [UInt16(81), 128, 169, 174, 176].flatMap { instructions(words, op: $0) }.filter { $0.dropFirst(2).contains(offset) }
    #expect(!reads.isEmpty, "the bounds check compares the coordinate without its ConstOffset")
  }

  /// Images and samplers passed to functions are passed by value, and no function is left with a pointer to one.
  @Test func reviewSamplersPassedToFunctions() throws {
    let layout = LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .combinedImageSampler),
                                                            DescriptorBinding(binding: 1, kind: .combinedImageSampler, count: 4)])],
                                pushConstantBytes: 4)
    let words = try lowered("samplerfn.frag", stage: .fragment, layout: layout)
    #expect(!instructions(words, op: 57).isEmpty, "the shader has no call left to check")
    _ = try compile(words)
  }

  /// A matrix input takes a location for each column.
  @Test func reviewMatrixVertexInput() throws {
    let layout = LoweringLayout(vertexBindings: [VertexBinding(binding: 0, stride: 24)],
                                vertexAttributes: (0..<3).map { VertexAttribute(location: UInt32($0), binding: 0, format: .rg32Float, offset: UInt32($0) * 8) })
    let words = try lowered("matrixin.vert", stage: .vertex, layout: layout)
    for (name, ir) in try compile(words) {
      var position = 0
      for (n, o) in ir.outputs.enumerated() where o.builtin == 0 { position = n }
      let machine = Machine(ir)
      var mem = FakeMemory(machine)
      let buffer = mem.place(f32(1, 2, 3, 4, 5, 6))
      machine.push = le(mem.root(vertexBuffers: [buffer]), bytes: 8)
      try machine.dispatch(groups: (1, 1, 1))
      let p = try #require(machine.stageOutputs[position], "\(name)").map { Float(bitPattern: UInt32(truncatingIfNeeded: $0)) }
      #expect(p == [21, 43, 65, 1], "\(name): \(p)")
    }
  }

  /// Under multiview an input attachment is fetched from the fragment's view's layer.
  @Test func reviewSubpassLoadUnderMultiview() throws {
    var layout = LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .inputAttachment)])])
    layout.multiview = true
    let words = try lowered("subpassmv.frag", stage: .fragment, layout: layout)
    // OpTypeImage: id, sampled type, dim, depth, arrayed, ...; the BuiltIn ViewIndex is 4440.
    #expect(instructions(words, op: 25).contains { $0.count >= 5 && $0[4] == 1 })
    #expect(instructions(words, op: 71).contains { $0.count == 3 && $0[1] == 11 && $0[2] == 4440 })
    _ = try compile(words)
  }
}
