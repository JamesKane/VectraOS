// SPDX-License-Identifier: BSD-3-Clause

// The states a pipeline leaves to commands past the first seven (`DynamicStates.extended`): each is laid over the pipeline's own
// where a command set it, and only where the pipeline named it; the draw's state, its blends and its blend shaders are then
// made as they are for a pipeline that stated them.

import GPUCore
import MaliCore
import Testing

@testable import GPUCoreMali

@Suite struct MaliExtendedState {
  /// A pipeline over one RGBA target and a depth and stencil target, with `dynamic` left to commands.
  private static func state(
    _ dynamic: DynamicStates, topology: PrimitiveTopology = .triangleList, raster: RasterizationState = RasterizationState(),
    depthStencil: DepthStencilState = DepthStencilState(), blend: ColorBlendAttachment = .opaque, logic: LogicOp? = nil
  ) -> GraphicsState {
    GraphicsState(
      topology: topology, restart: false, raster: raster, depthStencil: depthStencil, depthStencilFormat: .depth24stencil8, blend: blend,
      formats: [.rgba8], blends: [blend], constants: BlendConstants(), dynamic: dynamic, srgb: false,
      logicOp: logic.map { PipelineMapping.logic($0) }, fragmentCalls: false)
  }

  private static func draw(_ s: GraphicsState, _ d: DynamicValues) -> DrawPipelineState {
    PipelineMapping.drawState(s.applying(d), d, width: 16, height: 16)
  }

  @Test func theCommandsValueStandsOnlyWhereThePipelineNamedTheState() {
    var d = DynamicValues()
    d.cullMode = .back
    d.frontFace = .clockwise
    // The pipeline states its own and names neither: the command is not heard.
    let fixed = Self.state(DynamicStates(), raster: RasterizationState(cull: .front, frontFace: .counterClockwise))
    let a = Self.draw(fixed, d)
    #expect(a.cullFront && !a.cullBack && a.frontFaceCCW)
    // Named, the command's value is the draw's.
    let named = Self.state(.cullMode | .frontFace, raster: RasterizationState(cull: .front, frontFace: .counterClockwise))
    let b = Self.draw(named, d)
    #expect(!b.cullFront && b.cullBack && !b.frontFaceCCW)
    // Named and never set, the pipeline's own value.
    let c = Self.draw(named, DynamicValues())
    #expect(c.cullFront && !c.cullBack && c.frontFaceCCW)
    d.cullMode = .frontAndBack
    let e = Self.draw(named, d)
    #expect(e.cullFront && e.cullBack)
  }

  @Test func theTopologyAndRestartAreTheCommandsAndAListHasNoRestart() {
    var d = DynamicValues()
    d.topology = .lineStrip
    d.primitiveRestart = true
    let s = Self.state(.primitiveTopology | .primitiveRestart)
    let strip = Self.draw(s, d)
    #expect(strip.mode == .lineStrip && strip.primitiveRestart)
    d.topology = .lineList
    let list = Self.draw(s, d)
    #expect(list.mode == .lines && !list.primitiveRestart)
    d.topology = .pointList
    #expect(Self.draw(s, d).mode == .points)
  }

  @Test func depthAndStencilTestsAndOperationsAreTheCommands() throws {
    var d = DynamicValues()
    let s = Self.state(.depthTest | .depthWrite | .depthCompare | .stencilTest | .stencilOp)
    // Nothing on: the draw has no depth and stencil descriptor.
    #expect(Self.draw(s, d).depthStencil == nil)
    d.depthTest = true
    d.depthWrite = true
    d.depthCompare = .greater
    d.stencilTest = true
    d.frontOps = DynamicValues.StencilOps(fail: .keep, pass: .replace, depthFail: .zero, compare: .equal)
    d.backOps = DynamicValues.StencilOps(fail: .invert, pass: .keep, depthFail: .keep, compare: .always)
    let z = try #require(Self.draw(s, d).depthStencil)
    #expect(z.depthFunction == PipelineMapping.compare(.greater) && z.depthWrite && z.stencilTest)
    #expect(z.front.function == PipelineMapping.compare(.equal) && z.front.passOperation == PipelineMapping.stencilOperation(.replace))
    #expect(z.front.depthFailOperation == PipelineMapping.stencilOperation(.zero))
    #expect(z.back.failOperation == PipelineMapping.stencilOperation(.invert) && z.back.function == PipelineMapping.compare(.always))
    // The write is the test's: a write enabled with the test off writes nothing.
    d.depthTest = false
    let off = Self.draw(s, d)
    #expect(off.depthStencil?.depthWrite != true)
  }

  @Test func theStencilReferenceAndMasksStayThePipelinesWhileTheOperationsAreTheCommands() throws {
    var d = DynamicValues()
    d.stencilTest = true
    d.frontOps = DynamicValues.StencilOps(fail: .zero, pass: .zero, depthFail: .zero, compare: .never)
    let face = StencilFaceState(compareMask: 0x0F, writeMask: 0xF0, reference: 7)
    let s = Self.state(.stencilTest | .stencilOp, depthStencil: DepthStencilState(front: face, back: face))
    let z = try #require(Self.draw(s, d).depthStencil)
    #expect(z.front.reference == 7 && z.front.compareMask == 0x0F && z.front.writeMask == 0xF0)
    #expect(z.front.function == PipelineMapping.compare(.never))
    // The back face's operations were not set: they are the pipeline's.
    #expect(z.back.function == PipelineMapping.compare(.always))
  }

  @Test func discardBiasAndClampAreTheCommands() throws {
    var d = DynamicValues()
    let raster = RasterizationState(depthBiasConstant: 2, depthBiasSlope: 3)
    let s = Self.state(.depthBiasEnable | .depthClamp | .rasterizerDiscard, raster: raster)
    #expect(Self.draw(s, d).depthStencil == nil)
    d.depthBiasEnable = true
    let biased = try #require(Self.draw(s, d).depthStencil)
    // The pipeline's constants are the bias's; the enable is the command's.
    #expect(biased.depthBias && biased.biasConstant == 2 && biased.biasSlope == 3)
    d.depthBiasEnable = false
    d.depthClamp = true
    let clamped = try #require(Self.draw(s, d).depthStencil)
    #expect(!clamped.depthBias && !clamped.depthClip && clamped.clampToViewport)
    #expect(s.applying(d).raster.rasterizerDiscard == false)
    d.rasterizerDiscard = true
    #expect(s.applying(d).raster.rasterizerDiscard)
  }

  @Test func theSampleMaskAndAlphaToCoverageAreTheCommands() {
    var d = DynamicValues()
    d.sampleMask = 0b0101
    d.alphaToCoverage = true
    let s = Self.state(.sampleMask | .alphaToCoverage)
    let draw = Self.draw(s, d)
    #expect(draw.sampleMask == 0b0101 && draw.alphaToCoverage)
    #expect(!Self.draw(Self.state(DynamicStates()), d).alphaToCoverage)
  }

  @Test func blendEnableEquationAndWriteMaskAreEachTargetsOwn() {
    var d = DynamicValues()
    // One target, an opaque pipeline: the commands make it a blend over, with a mask.
    let s = Self.state(.blendEnable | .blendEquation | .writeMask)
    #expect(PipelineMapping.mayNeedBlendShader(s))
    d.blendEnable = [true]
    d.blendEquation = [ColorBlendEquation(srcColor: .srcAlpha, dstColor: .oneMinusSrcAlpha, srcAlpha: .one, dstAlpha: .oneMinusSrcAlpha)]
    d.writeMask = [.red | .green]
    let on = s.applying(d)
    #expect(on.blends[0].enabled && on.blends[0].srcColor == .srcAlpha && on.blends[0].dstColor == .oneMinusSrcAlpha)
    #expect(on.blends[0].writeMask == .red | .green && on.blend == on.blends[0])
    // A state the pipeline didn't name is its own.
    let enableOnly = Self.state(.blendEnable)
    let one = enableOnly.applying(d)
    #expect(one.blends[0].enabled && one.blends[0].srcColor == .one && one.blends[0].writeMask == .all)
    #expect(!PipelineMapping.mayNeedBlendShader(Self.state(DynamicStates())))
  }

  @Test func theLogicOperationIsTheEnableAndTheOperation() {
    var d = DynamicValues()
    // Both dynamic.
    let both = Self.state(.logicOp | .logicOpEnable)
    #expect(both.applying(d).logicOp == nil)
    d.logicOpEnable = true
    d.logicOp = .xor
    #expect(both.applying(d).logicOp == PipelineMapping.logic(.xor))
    d.logicOpEnable = false
    #expect(both.applying(d).logicOp == nil)
    // Only the operation: the pipeline's enable stands.
    let operationOnly = Self.state(.logicOp, logic: .and)
    #expect(operationOnly.applying(d).logicOp == PipelineMapping.logic(.xor))
    let disabled = Self.state(.logicOp)
    #expect(disabled.applying(d).logicOp == nil)
    #expect(PipelineMapping.mayNeedBlendShader(both))
  }
}
