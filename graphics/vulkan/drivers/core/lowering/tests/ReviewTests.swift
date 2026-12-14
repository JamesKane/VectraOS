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

  /// With robust images, the coordinate checked is the one fetched: the program's plus its offset.
  @Test func reviewRobustFetchChecksTheOffsetCoordinate() throws {
    var layout = LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .combinedImageSampler)])])
    layout.robustImages = true
    let words = try lowered("fetchoffset.frag", stage: .fragment, layout: layout)
    let signed = instructions(words, op: 21).filter { $0[1] == 32 && $0[2] == 1 }.map { $0[0] }
    let adds = instructions(words, op: 128).filter { signed.contains($0[0]) }
    #expect(!adds.isEmpty, "the bounds check compares the coordinate without its ConstOffset")
  }

  /// In a multiview pass subpassLoad reads the view's layer, so the texture it fetches from is an array.
  @Test func reviewSubpassLoadCanReadTheViewsLayer() throws {
    let layout = LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .inputAttachment)])])
    let words = try lowered("subpass.frag", stage: .fragment, layout: layout)
    #expect(instructions(words, op: 25).contains { $0[4] == 1 },
            "a subpass input is always fetched from layer 0: the layout has no view mask")
  }
}
