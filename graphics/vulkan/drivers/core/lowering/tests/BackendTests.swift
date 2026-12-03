// SPDX-License-Identifier: BSD-3-Clause

// The lowered programs through the Valhall backend: each compiles, and its instructions pass the ISA validator (the
// wait-slot, scheduling and register rules). The lowered saxpy compute shader also runs on the Valhall interpreter,
// over memory laid out as the root block and set records say, and its output is checked exactly.

import MaliCore
import ShaderCompiler
import ShaderTestKit
import Testing
import ValhallBackend
import ValhallBridge
import ValhallISA
import VulkanLowering

private struct Case {
  var shader: String
  var stage: VulkanLowering.ShaderStage
  var layout: LoweringLayout
}

private let saxpyLayout = LoweringLayout(
  sets: [
    SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .storageBuffer), DescriptorBinding(binding: 1, kind: .storageBuffer)])
  ], pushConstantBytes: 8)

private let robustLayout: LoweringLayout = {
  var l = LoweringLayout(
    sets: [
      SetLayout(bindings: [
        DescriptorBinding(binding: 0, kind: .storageBuffer), DescriptorBinding(binding: 1, kind: .uniformBuffer),
        DescriptorBinding(binding: 2, kind: .storageBuffer),
      ])
    ], pushConstantBytes: 8)
  l.robustBuffers = true
  return l
}()

private let robustVertexLayout: LoweringLayout = {
  var l = LoweringLayout(
    vertexBindings: [VertexBinding(binding: 0, stride: 16), VertexBinding(binding: 1, stride: 8, perInstance: true)],
    vertexAttributes: [
      VertexAttribute(location: 0, binding: 0, format: .rgb32Float, offset: 0),
      VertexAttribute(location: 1, binding: 0, format: .rgba8Unorm, offset: 12),
      VertexAttribute(location: 2, binding: 1, format: .rg32Float, offset: 0),
    ])
  l.robustBuffers = true
  return l
}()

private let cases: [Case] = [
  Case(shader: "saxpy.comp", stage: .compute, layout: saxpyLayout),
  Case(shader: "robust.comp", stage: .compute, layout: robustLayout),
  Case(
    shader: "fetch2d.frag", stage: .fragment,
    layout: {
      var l = LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .combinedImageSampler)])])
      l.robustImages = true
      return l
    }()),
  Case(shader: "geometry.vert", stage: .vertex, layout: robustVertexLayout),
  // A multisampled fetch, bounded with robust image access by the image's size and its samples.
  Case(
    shader: "msfetch.comp", stage: .compute,
    layout: {
      var l = LoweringLayout(sets: [
        SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .sampledImage), DescriptorBinding(binding: 1, kind: .storageBuffer)])
      ])
      l.robustImages = true
      return l
    }()),
  // The length of a runtime array whose stride is not a power of two is a division of a 64-bit size.
  Case(
    shader: "records.comp", stage: .compute,
    layout: LoweringLayout(sets: [
      SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .storageBuffer), DescriptorBinding(binding: 1, kind: .storageBuffer)])
    ])),
  Case(
    shader: "arrayed.comp", stage: .compute,
    layout: LoweringLayout(
      sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .storageBuffer, count: 3)])], pushConstantBytes: 4)),
  Case(
    shader: "textured.frag", stage: .fragment,
    layout: LoweringLayout(sets: [
      nil,
      SetLayout(bindings: [
        DescriptorBinding(binding: 0, kind: .uniformBuffer), DescriptorBinding(binding: 1, kind: .combinedImageSampler),
      ]),
    ])),
  Case(
    shader: "arrayed.frag", stage: .fragment,
    layout: LoweringLayout(sets: [
      SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .sampledImage, count: 4), DescriptorBinding(binding: 1, kind: .sampler)])
    ])),
  // A cube, an arrayed and a 3D image, sampled (and the arrayed one fetched, bounded with robust image access).
  Case(
    shader: "cube.frag", stage: .fragment,
    layout: LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .combinedImageSampler)])])),
  // A depth comparison sampler (the reference rides with the coordinates; the sampler holds the function).
  Case(
    shader: "shadow2d.frag", stage: .fragment,
    layout: LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .combinedImageSampler)])])),
  Case(
    shader: "volume.frag", stage: .fragment,
    layout: LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .combinedImageSampler)])])),
  Case(
    shader: "array2d.frag", stage: .fragment,
    layout: {
      var l = LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .combinedImageSampler)])])
      l.robustImages = true
      return l
    }()),
  Case(
    shader: "geometry.vert", stage: .vertex,
    layout: LoweringLayout(
      vertexBindings: [VertexBinding(binding: 0, stride: 16), VertexBinding(binding: 1, stride: 8, perInstance: true)],
      vertexAttributes: [
        VertexAttribute(location: 0, binding: 0, format: .rgb32Float, offset: 0),
        VertexAttribute(location: 1, binding: 0, format: .rgba8Unorm, offset: 12),
        VertexAttribute(location: 2, binding: 1, format: .rg32Float, offset: 0),
      ])),
  Case(
    shader: "indexed.vert", stage: .vertex,
    layout: LoweringLayout(
      vertexBindings: [VertexBinding(binding: 0, stride: 20)],
      vertexAttributes: [
        VertexAttribute(location: 0, binding: 0, format: .r32Float, offset: 0),
        VertexAttribute(location: 1, binding: 0, format: .rg32Sint, offset: 4),
        VertexAttribute(location: 2, binding: 0, format: .r32Uint, offset: 12),
      ])),
]

private func broken(_ rules: [Violation], _ what: String) -> [String] {
  rules.map { what + ": " + $0.rule + " at " + String($0.instruction) + ": " + $0.message }
}

/// What a dispatch of `grid` workgroups from `base` records, run through the lowering: for each invocation, WorkgroupId and
/// GlobalInvocationId (`dispatchbase.comp`'s six words), each in the place its own numbering gives. The shader's workgroups are
/// 4 by 2 invocations. `forBase` is whether the program is lowered for dispatch from a base (and the root block holds it).
private func recordedByDispatch(forBase: Bool, base: (UInt32, UInt32, UInt32), grid: (UInt32, UInt32, UInt32)) throws -> [UInt32] {
  var layout = LoweringLayout(sets: [SetLayout(bindings: [DescriptorBinding(binding: 0, kind: .storageBuffer)])], pushConstantBytes: 12)
  layout.dispatchBase = forBase
  let ir = try IRModule.lower(try SPIRVModule.parse(words: try lowered("dispatchbase.comp", stage: .compute, layout: layout)))
  let cs = try ValhallBackend.compile(ir)
  let groups = Int(grid.0 * grid.1 * grid.2)
  let outBytes = 4 * 6 * 8 * groups
  let sizes = [RootBlock.dispatchBaseSize, 16, outBytes]
  var addresses: [UInt64] = []
  var next: UInt64 = 0x1000_0000
  for s in sizes {
    addresses.append(next)
    next += UInt64((s + 4096 + 4095) / 4096 * 4096)
  }
  var root = [UInt8](repeating: 0, count: RootBlock.dispatchBaseSize)
  put64(&root, RootBlock.setsOffset, addresses[1])
  // The program subtracts the base it is told of, which is the dispatch's own: none where it is not lowered for one.
  let told = forBase ? base : (0, 0, 0)
  put32(&root, RootBlock.pushConstantsOffset, told.0)
  put32(&root, RootBlock.pushConstantsOffset + 4, told.1)
  put32(&root, RootBlock.pushConstantsOffset + 8, told.2)
  if forBase {
    put32(&root, RootBlock.dispatchBaseOffset, base.0)
    put32(&root, RootBlock.dispatchBaseOffset + 4, base.1)
    put32(&root, RootBlock.dispatchBaseOffset + 8, base.2)
  }
  let record = bufferDescriptor(addresses[2], range: outBytes)
  let result = try HostRun.dispatch(
    cs,
    buffers: [
      Buffer(set: 9, binding: 0, bytes: root), Buffer(set: 9, binding: 1, bytes: record),
      Buffer(set: 9, binding: 2, bytes: [UInt8](repeating: 0xEE, count: outBytes)),
    ], push: [UInt32(truncatingIfNeeded: addresses[0]), UInt32(truncatingIfNeeded: addresses[0] >> 32)], grid: grid)
  return ShaderTestKit.words(result[2].bytes)
}

/// The words `recordedByDispatch` should give for workgroups numbered from `base`.
private func recordedWant(base: (UInt32, UInt32, UInt32), grid: (UInt32, UInt32, UInt32)) -> [UInt32] {
  var want: [UInt32] = []
  for gz in 0..<grid.2 {
    for gy in 0..<grid.1 {
      for gx in 0..<grid.0 {
        for ly in 0..<UInt32(2) {
          for lx in 0..<UInt32(4) {
            let wid = (gx + base.0, gy + base.1, gz + base.2)
            want += [wid.0, wid.1, wid.2, wid.0 * 4 + lx, wid.1 * 2 + ly, wid.2]
          }
        }
      }
    }
  }
  return want
}

@Suite struct BackendTests {
  @Test func everyLoweredProgramCompilesAndPassesTheValidator() throws {
    for c in cases {
      let ir = try IRModule.lower(try SPIRVModule.parse(words: try lowered(c.shader, stage: c.stage, layout: c.layout)))
      if c.stage == .compute {
        let cs = try ValhallBackend.compile(ir)
        #expect(!cs.instructions.isEmpty, "\(c.shader)")
        let o = ValidatorOptions(arch: 12, stage: .compute, registerClass: cs.shader.registerClass == .r32 ? .class32 : .class64)
        #expect(broken(ISATable.shared.validate(cs.instructions, options: o), c.shader) == [])
      } else {
        let g = try ValhallBackend.compileGraphics(ir)
        #expect(!g.instructions.isEmpty, "\(c.shader)")
        let stage: ValhallISA.ShaderStage = c.stage == .vertex ? .vertex : .fragment
        let o = ValidatorOptions(arch: 12, stage: stage, registerClass: .class64)
        #expect(broken(ISATable.shared.validate(g.instructions, options: o), c.shader) == [])
      }
    }
  }

  /// The robust shader on the Valhall interpreter, at indices past its ranges: the reads are zero and the writes and the
  /// atomic change none of the buffers.
  @Test func theRobustShaderRunsOnTheValhallInterpreterPastItsRanges() throws {
    let ir = try IRModule.lower(try SPIRVModule.parse(words: try lowered("robust.comp", stage: .compute, layout: robustLayout)))
    let cs = try ValhallBackend.compile(ir)
    // The buffers, in the order HostRun maps them: the root block, the set record, the three buffers, the scratch memory.
    let data = bytes([10, 11, 12, 13] + [UInt32](repeating: 0xDEAD_BEEF, count: 12))
    let ubo = bytes((0..<32).map { 100 + UInt32($0) })
    let out = bytes([UInt32](repeating: 0xFFFF_FFFF, count: 4))
    let scratch = [UInt8](repeating: 0, count: 2 * RootBlock.scratchBytes)
    let sizes = [RootBlock.robustSize, 48, data.count, ubo.count, out.count, scratch.count]
    var addresses: [UInt64] = []
    var next: UInt64 = 0x1000_0000
    for s in sizes {
      addresses.append(next)
      next += UInt64((s + 4096 + 4095) / 4096 * 4096)
    }
    let record = bufferDescriptor(addresses[2], range: 16) + bufferDescriptor(addresses[3], range: 32)
      + bufferDescriptor(addresses[4], range: 16)
    for (i, j, wantOut, wantData) in [
      (UInt32(1), UInt32(2), [11, 7, 104, 8] as [UInt32], [10, 11, 8, 13] as [UInt32]),
      (5, 6, [0, 0, 0, 0], [10, 11, 12, 13]),
      (0xFFFF_FFFF, 0xFFFF_FFF0, [0, 0, 0, 0], [10, 11, 12, 13]),
    ] {
      var root = [UInt8](repeating: 0, count: RootBlock.robustSize)
      put64(&root, RootBlock.setsOffset, addresses[1])
      put64(&root, RootBlock.scratchOffset, addresses[5])
      put32(&root, RootBlock.pushConstantsOffset, i)
      put32(&root, RootBlock.pushConstantsOffset + 4, j)
      let buffers = [
        Buffer(set: 9, binding: 0, bytes: root), Buffer(set: 9, binding: 1, bytes: record), Buffer(set: 9, binding: 2, bytes: data),
        Buffer(set: 9, binding: 3, bytes: ubo), Buffer(set: 9, binding: 4, bytes: out), Buffer(set: 9, binding: 5, bytes: scratch),
      ]
      let result = try HostRun.dispatch(
        cs, buffers: buffers, push: [UInt32(truncatingIfNeeded: addresses[0]), UInt32(truncatingIfNeeded: addresses[0] >> 32)],
        grid: (1, 1, 1))
      let gotData = ShaderTestKit.words(result[2].bytes)
      let gotOut = ShaderTestKit.words(result[4].bytes)
      // r0 and r3 read what the program's indices name where they are inside; r1 is the atomic's old value, which past a
      // range is whatever the scratch memory held (the sink is written there, so any value).
      #expect(gotOut[0] == wantOut[0] && gotOut[2] == wantOut[2], "i = \(i), j = \(j): \(gotOut)")
      if j == 2 { #expect(gotOut == wantOut, "\(gotOut)") }
      #expect(Array(gotData[0..<4]) == wantData, "i = \(i), j = \(j): \(gotData)")
      #expect(gotData[4...].allSatisfy { $0 == 0xDEAD_BEEF }, "past the range: \(gotData)")
      #expect(result[3].bytes == ubo, "the uniform buffer")
    }
  }

  /// A fetch of a texel buffer of 8 elements by 16 invocations, lowered with robust images: the elements past the 8th are zero
  /// in every channel (a texel buffer of one channel has (R, 0, 0, 1) inside), where the fetch reads past the buffer's end.
  @Test func aTexelBufferFetchPastItsEndIsZeroWithRobustImages() throws {
    var layout = LoweringLayout(sets: [
      SetLayout(bindings: [
        DescriptorBinding(binding: 0, kind: .uniformTexelBuffer), DescriptorBinding(binding: 1, kind: .storageTexelBuffer),
        DescriptorBinding(binding: 2, kind: .storageBuffer),
      ])
    ])
    layout.robustImages = true
    let words = try lowered("texelbuffer.comp", stage: .compute, layout: layout)
    let ir = try IRModule.lower(try SPIRVModule.parse(words: words))
    let cs = try ValhallBackend.compile(ir)
    let o = ValidatorOptions(arch: 12, stage: .compute, registerClass: cs.shader.registerClass == .r32 ? .class32 : .class64)
    #expect(broken(ISATable.shared.validate(cs.instructions, options: o), "texelbuffer.comp robust") == [])
    let r32float: UInt32 = 167 << 12 | 16
    let r32uint: UInt32 = 133 << 12 | 16
    let source: [Float] = (0..<8).map { Float($0) * 0.5 + 0.25 }
    let sourceBytes = bytes(source)
    let sizes = [RootBlock.size, 64, 4 * 4 * 16]
    var addresses: [UInt64] = []
    var next: UInt64 = 0x1000_0000
    for s in sizes {
      addresses.append(next)
      next += UInt64((s + 4096 + 4095) / 4096 * 4096)
    }
    var root = [UInt8](repeating: 0, count: RootBlock.size)
    put64(&root, RootBlock.setsOffset, addresses[1])
    var record = bufferDescriptor(0, range: 0) + bufferDescriptor(0, range: 0)
    record += bufferDescriptor(addresses[2], range: 4 * 4 * 16)
    let result = try HostRun.dispatch(
      cs,
      buffers: [
        Buffer(set: 9, binding: 0, bytes: root), Buffer(set: 9, binding: 1, bytes: record),
        Buffer(set: 9, binding: 2, bytes: [UInt8](repeating: 0xEE, count: 4 * 4 * 16)),
      ], images: [], push: [UInt32(truncatingIfNeeded: addresses[0]), UInt32(truncatingIfNeeded: addresses[0] >> 32)], grid: (1, 1, 1),
      texelBuffers: [
        HostTexelBuffer(set: 0, binding: 3, .init(bytes: sourceBytes, stride: 4, conversion: r32float)),
        HostTexelBuffer(set: 0, binding: 4, .init(bytes: [UInt8](repeating: 0xEE, count: 64), stride: 4, conversion: r32uint)),
      ])
    let got = ShaderTestKit.words(result.buffers[2].bytes)
    var want: [UInt32] = []
    for i in 0..<16 { want += i < 8 ? [source[i].bitPattern, 0, 0, Float(1).bitPattern] : [0, 0, 0, 0] }
    #expect(got == want)
  }

  /// The saxpy shader on the Valhall interpreter: the root block, the set record and the buffers are interpreter
  /// memory at the addresses `HostRun.dispatch` maps its buffers at, which are known before it runs.
  @Test func theLoweredSaxpyRunsOnTheValhallInterpreter() throws {
    let ir = try IRModule.lower(try SPIRVModule.parse(words: try lowered("saxpy.comp", stage: .compute, layout: saxpyLayout)))
    let cs = try ValhallBackend.compile(ir)
    let inLength = 100
    let outLength = 96
    let count: UInt32 = 98
    let input = (0..<inLength).map { Float($0) * 0.5 - 3 }
    let sentinel: Float = -7777
    // HostRun maps buffer k at 0x1000_0000 plus the sizes of the ones before, each rounded up past a page.
    let sizes = [RootBlock.size, 32, 4 * inLength, 4 * (outLength + 32)]
    var addresses: [UInt64] = []
    var next: UInt64 = 0x1000_0000
    for s in sizes {
      addresses.append(next)
      next += UInt64((s + 4096 + 4095) / 4096 * 4096)
    }
    var record = bufferDescriptor(addresses[2], range: 4 * inLength)
    record += bufferDescriptor(addresses[3], range: 4 * outLength)
    var root = [UInt8](repeating: 0, count: RootBlock.size)
    put64(&root, RootBlock.setsOffset, addresses[1])
    put32(&root, RootBlock.pushConstantsOffset, Float(2.5).bitPattern)
    put32(&root, RootBlock.pushConstantsOffset + 4, count)
    let out = [Float](repeating: sentinel, count: outLength + 32)
    let buffers = [
      Buffer(set: 9, binding: 0, bytes: root), Buffer(set: 9, binding: 1, bytes: record),
      Buffer(set: 9, binding: 2, bytes: bytes(input)), Buffer(set: 9, binding: 3, bytes: bytes(out)),
    ]
    let result = try HostRun.dispatch(
      cs, buffers: buffers, push: [UInt32(truncatingIfNeeded: addresses[0]), UInt32(truncatingIfNeeded: addresses[0] >> 32)],
      grid: (2, 1, 1))
    let got = floats(result[3].bytes)
    var want = [Float](repeating: sentinel, count: outLength + 32)
    for i in 0..<Int(min(UInt32(inLength), min(UInt32(outLength), count))) { want[i] = input[i] * 2.5 + Float(i) }
    #expect(got == want)
    #expect(result[2].bytes == bytes(input))
  }

  /// A program lowered for dispatch from a base reads WorkgroupId as the hardware's plus the root block's base, and
  /// GlobalInvocationId as the hardware's plus the base times the workgroup's size.
  @Test func aDispatchFromABaseOffsetsWorkgroupIdAndGlobalInvocationId() throws {
    let base: (UInt32, UInt32, UInt32) = (3, 5, 7)
    let grid: (UInt32, UInt32, UInt32) = (2, 3, 2)
    #expect(try recordedByDispatch(forBase: true, base: base, grid: grid) == recordedWant(base: base, grid: grid))
  }

  /// A base of zero, and a program not lowered for one, number from zero: the lowering changes nothing.
  @Test func aDispatchWithNoBaseIsNumberedFromZero() throws {
    let grid: (UInt32, UInt32, UInt32) = (2, 3, 1)
    let zero: (UInt32, UInt32, UInt32) = (0, 0, 0)
    #expect(try recordedByDispatch(forBase: true, base: zero, grid: grid) == recordedWant(base: zero, grid: grid))
    #expect(try recordedByDispatch(forBase: false, base: (3, 5, 7), grid: grid) == recordedWant(base: zero, grid: grid))
  }
}
