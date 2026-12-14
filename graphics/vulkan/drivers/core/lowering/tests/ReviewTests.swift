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
}
