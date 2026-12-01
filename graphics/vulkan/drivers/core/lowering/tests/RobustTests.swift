// SPDX-License-Identifier: BSD-3-Clause

// Robust buffer access in the lowering (Robust.swift): the same programs lowered with `robustBuffers` and run over
// memory whose buffers are longer than their descriptors' ranges say, with indices the programs never checked. A read
// past a range is zero, and a write or an atomic past it changes nothing of any buffer.

import ShaderCompiler
import ShaderTestKit
import Testing
import ValhallBackend
@testable import VulkanLowering

private let robustSet = SetLayout(bindings: [
  DescriptorBinding(binding: 0, kind: .storageBuffer), DescriptorBinding(binding: 1, kind: .uniformBuffer),
  DescriptorBinding(binding: 2, kind: .storageBuffer),
])

@Suite struct RobustBufferTests {
  /// The shader over a storage buffer of 16 bytes of range (four words, 10 to 13) in a 64-byte one of sentinels, and a
  /// uniform buffer of 32 bytes of range (two vec4s, words 100 up) in a 128-byte one. Returns the words of the storage
  /// buffer and `outb.r`.
  private func run(i: UInt32, j: UInt32, robust: Bool = true) throws -> [(name: String, data: [UInt32], out: [UInt32])] {
    var layout = LoweringLayout(sets: [robustSet], pushConstantBytes: 8)
    layout.robustBuffers = robust
    let words = try lowered("robust.comp", stage: .compute, layout: layout)
    var results: [(String, [UInt32], [UInt32])] = []
    for (name, ir) in try compile(words) {
      let machine = Machine(ir)
      var mem = FakeMemory(machine)
      let data = mem.place(bytes([10, 11, 12, 13] + [UInt32](repeating: 0xDEAD_BEEF, count: 12)))
      let ubo = mem.place(bytes((0..<32).map { 100 + UInt32($0) }))
      let out = mem.place(bytes([UInt32](repeating: 0xFFFF_FFFF, count: 4)))
      let record = bufferDescriptor(data, range: 16) + bufferDescriptor(ubo, range: 32) + bufferDescriptor(out, range: 16)
      #expect(record.count == robustSet.size)
      let set = mem.place(record)
      let scratch = mem.place([UInt8](repeating: 0, count: 2 * RootBlock.scratchBytes))
      machine.push = le(mem.root(sets: [set], push: le(UInt64(i) | UInt64(j) << 32, bytes: 8), scratch: scratch), bytes: 8)
      try machine.dispatch(groups: (1, 1, 1))
      results.append((name, ShaderTestKit.words(mem.read(data)), ShaderTestKit.words(mem.read(out))))
    }
    return results
  }

  @Test func accessesInsideTheRangesAreWhatTheProgramMeans() throws {
    for r in try run(i: 1, j: 2) {
      // r0 = data[1]; data[2] = 7, then the atomic returns 7 and leaves 8; r2 = ubo.u[1].x = word 4; r3 = data[2].
      #expect(r.out == [11, 7, 104, 8], "\(r.name)")
      #expect(Array(r.data[0..<4]) == [10, 11, 8, 13], "\(r.name)")
      #expect(r.data[4...].allSatisfy { $0 == 0xDEAD_BEEF }, "\(r.name)")
    }
  }

  @Test func readsPastTheRangesAreZeroAndWritesChangeNothing() throws {
    // data[5] and ubo.u[5] are inside the buffers and past the ranges, as are the program's writes at data[5].
    for r in try run(i: 5, j: 5) {
      #expect(r.out[0] == 0 && r.out[2] == 0 && r.out[3] == 0, "reads past the range are zero, \(r.name): \(r.out)")
      #expect(Array(r.data[0..<4]) == [10, 11, 12, 13], "the range is as it was, \(r.name)")
      #expect(r.data[4...].allSatisfy { $0 == 0xDEAD_BEEF }, "nothing past the range is written, \(r.name): \(r.data)")
    }
  }

  @Test func anIndexFarOutsideIsAsHarmlessAsOneJustPast() throws {
    // 0xFFFF_FFFF words is 16 GiB from the buffer: the offset wraps no further than the check can tell.
    for r in try run(i: 0xFFFF_FFFF, j: 0xFFFF_FFF0) {
      #expect(r.out[0] == 0 && r.out[2] == 0, "\(r.name): \(r.out)")
      #expect(Array(r.data[0..<4]) == [10, 11, 12, 13], "\(r.name)")
      #expect(r.data[4...].allSatisfy { $0 == 0xDEAD_BEEF }, "\(r.name)")
    }
  }

  @Test func theLastWordOfTheRangeIsInsideAndTheNextIsNot() throws {
    for r in try run(i: 3, j: 3) {
      #expect(r.out == [13, 7, 0, 8], "data[3] is the range's last word, ubo.u[3] is past its own: \(r.name): \(r.out)")
      #expect(Array(r.data[0..<4]) == [10, 11, 12, 8], "\(r.name)")
    }
    for r in try run(i: 4, j: 4) {
      #expect(r.out[0] == 0 && r.out[3] == 0, "\(r.name)")
      #expect(Array(r.data[0..<4]) == [10, 11, 12, 13], "\(r.name)")
    }
  }

  @Test func withoutTheFlagTheLoweringAddsNoCheck() throws {
    var layout = LoweringLayout(sets: [robustSet], pushConstantBytes: 8)
    let plain = try lowered("robust.comp", stage: .compute, layout: layout)
    layout.robustBuffers = true
    let robust = try lowered("robust.comp", stage: .compute, layout: layout)
    #expect(robust.count > plain.count)
    // No compare against a range, no select between addresses: the plain program has neither.
    #expect(instructions(plain, op: 176).isEmpty && instructions(plain, op: 169).isEmpty)
    #expect(!instructions(robust, op: 176).isEmpty && !instructions(robust, op: 169).isEmpty)
  }
}

@Suite struct RobustVertexTests {
  private static var layout: LoweringLayout {
    var l = LoweringLayout(
      vertexBindings: [VertexBinding(binding: 0, stride: 16), VertexBinding(binding: 1, stride: 8, perInstance: true)],
      vertexAttributes: [
        VertexAttribute(location: 0, binding: 0, format: .rgb32Float, offset: 0),
        VertexAttribute(location: 1, binding: 0, format: .rgba8Unorm, offset: 12),
        VertexAttribute(location: 2, binding: 1, format: .rg32Float, offset: 0),
      ])
    l.robustBuffers = true
    return l
  }

  @Test func aFetchPastTheBufferReadsZeros() throws {
    let words = try lowered("geometry.vert", stage: .vertex, layout: Self.layout)
    var vertexBytes: [UInt8] = []
    for v in 0..<4 { vertexBytes += bytes([Float(v + 1), 2, 3]) + [10, 20, 30, 40] }
    let instanceBytes = bytes([Float(0.5), -1])
    for (name, ir) in try compile(words) {
      var positionOutput = -1
      for (n, o) in ir.outputs.enumerated() where o.builtin == 0 { positionOutput = n }
      // Vertices 0 to 2 are in the 48 bytes the range gives (the buffer holds 64), vertex 3 is past them.
      for vertex in 0..<4 {
        let machine = Machine(ir)
        var mem = FakeMemory(machine)
        let vb0 = mem.place(vertexBytes)
        let vb1 = mem.place(instanceBytes)
        let scratch = mem.place([UInt8](repeating: 0, count: 2 * RootBlock.scratchBytes))
        machine.push = le(mem.root(vertexBuffers: [vb0, vb1], scratch: scratch, vertexRanges: [48, 8]), bytes: 8)
        machine.vertexIndex = UInt64(vertex)
        try machine.dispatch(groups: (1, 1, 1))
        let position = try #require(machine.stageOutputs[positionOutput], "\(name)").map { Float(bitPattern: UInt32(truncatingIfNeeded: $0)) }
        if vertex < 3 {
          #expect(position == [Float(vertex + 1) + 0.5, 2 - 1, 3, 1], "vertex \(vertex), \(name): \(position)")
        } else {
          // The position and the colour of vertex 3 are zeros; the instance's shift is inside its range.
          #expect(position == [0.5, -1, 0, 1], "vertex \(vertex), \(name): \(position)")
        }
      }
    }
  }
}
