// SPDX-License-Identifier: BSD-3-Clause

// `DynamicValues`, the state a pass's commands set: what a pipeline that leaves states to commands has in force at a draw
// (`effective(for:)`), which every backend that keeps the state itself, as Mali does, or sends it to a host, as Vulkan does, reads.

import Testing

@testable import GPUCore

@Suite struct DynamicValuesTests {
  private func descriptor(_ dynamic: DynamicStates, colors: Int = 1) -> GraphicsPipelineDescriptor {
    var d = GraphicsPipelineDescriptor(
      vertex: [], fragment: [], colorFormats: [PixelFormat](repeating: .rgba8, count: colors), dynamic: dynamic)
    d.rasterization.cull = .back
    d.rasterization.frontFace = .clockwise
    d.depthStencil.depthTest = true
    d.depthStencil.front = StencilFaceState(failOp: .replace, passOp: .invert, depthFailOp: .zero, compare: .less)
    d.multisample.sampleMask = 0x5
    d.logicOp = .xor
    d.attachmentBlends = [ColorBlendAttachment(enabled: true, srcColor: .srcAlpha, dstColor: .oneMinusSrcAlpha, writeMask: .red)]
    return d
  }

  @Test func nothingIsReturnedForAStateThePipelineFixed() {
    var v = DynamicValues()
    v.cullMode = .front
    #expect(v.effective(for: descriptor(.blendConstants | .lineWidth)).isEmpty)
    #expect(v.effective(for: descriptor(.depthTest)) == [.depthTest(true)])
  }

  @Test func theDefaultsAreThePipelinesOwnValues() {
    let all = DynamicValues().effective(for: descriptor(.extended))
    #expect(all.contains(.cullMode(.back)) && all.contains(.frontFace(.clockwise)) && all.contains(.depthTest(true)))
    #expect(all.contains(.stencilOp(.front, fail: .replace, pass: .invert, depthFail: .zero, compare: .less)))
    #expect(all.contains(.stencilOp(.back, fail: .keep, pass: .keep, depthFail: .keep, compare: .always)))
    #expect(all.contains(.sampleMask(5)) && all.contains(.logicOp(.xor)) && all.contains(.logicOpEnable(true)))
    #expect(all.contains(.blendEnable(first: 0, [true])) && all.contains(.writeMask(first: 0, [.red])))
    #expect(all.contains(.blendEquation(first: 0, [ColorBlendEquation(srcColor: .srcAlpha, dstColor: .oneMinusSrcAlpha)])))
    // A pipeline with no logic operation has it off and `copy` for the day it is switched on.
    var none = descriptor(.logicOp | .logicOpEnable)
    none.logicOp = nil
    #expect(DynamicValues().effective(for: none) == [.logicOp(.copy), .logicOpEnable(false)])
  }

  @Test func aValueACommandSetStandsForTheNextPipelineToo() {
    var v = DynamicValues()
    v.apply(.cullMode(.front))
    v.apply(.depthWrite(true))
    let a = v.effective(for: descriptor(.cullMode | .depthWrite | .frontFace))
    #expect(a == [.cullMode(.front), .frontFace(.clockwise), .depthWrite(true)])
    // Another pipeline that names the cull mode sees it; one that doesn't name it isn't given it.
    #expect(v.effective(for: descriptor(.cullMode)) == [.cullMode(.front)])
    #expect(v.effective(for: descriptor(.frontFace)) == [.frontFace(.clockwise)])
    // A new pass has none set.
    #expect(DynamicValues().effective(for: descriptor(.cullMode)) == [.cullMode(.back)])
  }

  @Test func eachFaceAndEachTargetKeepsItsOwnValue() {
    var v = DynamicValues()
    v.apply(.stencilOp(.back, fail: .invert, pass: .zero, depthFail: .keep, compare: .equal))
    v.apply(.blendEnable(first: 1, [false, true]))
    v.apply(.writeMask(first: 2, [.green]))
    var d = descriptor(.stencilOp | .blendEnable | .writeMask, colors: 3)
    d.attachmentBlends = [ColorBlendAttachment(enabled: true, writeMask: .red)]
    let e = v.effective(for: d)
    // The front face is the pipeline's; the back is the command's.
    #expect(e.contains(.stencilOp(.front, fail: .replace, pass: .invert, depthFail: .zero, compare: .less)))
    #expect(e.contains(.stencilOp(.back, fail: .invert, pass: .zero, depthFail: .keep, compare: .equal)))
    // Target 0 is the pipeline's, 1 and 2 the command's; the mask of target 2 is the command's alone.
    #expect(e.contains(.blendEnable(first: 0, [true, false, true])))
    #expect(e.contains(.writeMask(first: 0, [.red, .red, .green])))
    // Both faces at once set both.
    v.apply(.stencilOp(.both, fail: .keep, pass: .keep, depthFail: .keep, compare: .never))
    #expect(v.frontOps == v.backOps)
  }
}
