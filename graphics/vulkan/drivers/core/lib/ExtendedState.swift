// SPDX-License-Identifier: BSD-3-Clause

// The state a pipeline leaves to commands past the first seven: Vulkan 1.3's (cull mode, front face, primitive topology, the
// viewports and scissors with a count, depth and stencil tests and operations, rasterizer discard, depth bias enable, primitive
// restart) and the extended dynamic state extensions' (logic operation, polygon mode, depth clamp, sample mask, alpha to
// coverage, and each colour attachment's blend enable, equation and write mask). Each command records its value in the command
// buffer; the draw that follows a pipeline naming the state sends the value to the core where it differs from what the core has
// (`sendExtendedState`), as the first seven are.
//
// What the layer doesn't take (the rasterization sample count the pass has, tessellation state, alpha to one, the NV and
// provoking-vertex states) has no entry here: its feature bit is clear and a pipeline naming it is refused.

import GPUCore
import TDVulkan

private func bufferOf(_ commandBuffer: VkCommandBuffer?) -> CommandBufferObject? {
  unsafe Handle.get(commandBuffer, CommandBufferObject.self)
}

func core_vkCmdSetCullMode(_ commandBuffer: VkCommandBuffer?, _ cullMode: VkCullModeFlags) {
  guard let b = unsafe bufferOf(commandBuffer) else { return }
  let front = cullMode & VK_CULL_MODE_FRONT_BIT.rawValue != 0
  let back = cullMode & VK_CULL_MODE_BACK_BIT.rawValue != 0
  b.state.cullMode = front && back ? .frontAndBack : front ? .front : back ? .back : CullMode.none
}

func core_vkCmdSetFrontFace(_ commandBuffer: VkCommandBuffer?, _ frontFace: VkFrontFace) {
  guard let b = unsafe bufferOf(commandBuffer) else { return }
  b.state.frontFace = frontFace == VK_FRONT_FACE_CLOCKWISE ? .clockwise : .counterClockwise
}

func core_vkCmdSetPrimitiveTopology(_ commandBuffer: VkCommandBuffer?, _ topology: VkPrimitiveTopology) {
  guard let b = unsafe bufferOf(commandBuffer) else { return }
  guard let t = primitiveTopology(topology), t != .patchList else {
    b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "a dynamic primitive topology of patches or adjacency")
    return
  }
  b.state.topology = t
}

func core_vkCmdSetViewportWithCount(_ commandBuffer: VkCommandBuffer?, _ viewportCount: UInt32, _ pViewports: UnsafePointer<VkViewport>?) {
  guard let b = unsafe bufferOf(commandBuffer), let v = unsafe pViewports, viewportCount > 0 else { return }
  if Int(viewportCount) > 1 && !b.device.gpu.limits.features.multiViewport || Int(viewportCount) > Int(max(b.device.gpu.limits.maxViewports, 1)) {
    b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "more viewports than the device has")
    return
  }
  // The viewports are these; the ones a command set before and these don't name are not in force.
  b.state.viewports = (0..<Int(viewportCount)).map { unsafe viewport(v[$0]) }
  b.state.viewportCount = Int(viewportCount)
}

func core_vkCmdSetScissorWithCount(_ commandBuffer: VkCommandBuffer?, _ scissorCount: UInt32, _ pScissors: UnsafePointer<VkRect2D>?) {
  guard let b = unsafe bufferOf(commandBuffer), let s = unsafe pScissors, scissorCount > 0 else { return }
  if Int(scissorCount) > 1 && !b.device.gpu.limits.features.multiViewport || Int(scissorCount) > Int(max(b.device.gpu.limits.maxViewports, 1)) {
    b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "more scissors than the device has")
    return
  }
  b.state.scissors = (0..<Int(scissorCount)).map { unsafe renderArea(s[$0]) }
  b.state.scissorCount = Int(scissorCount)
}

func core_vkCmdSetDepthTestEnable(_ commandBuffer: VkCommandBuffer?, _ depthTestEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.depthTest = depthTestEnable != 0
}

func core_vkCmdSetDepthWriteEnable(_ commandBuffer: VkCommandBuffer?, _ depthWriteEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.depthWrite = depthWriteEnable != 0
}

func core_vkCmdSetDepthCompareOp(_ commandBuffer: VkCommandBuffer?, _ depthCompareOp: VkCompareOp) {
  unsafe bufferOf(commandBuffer)?.state.depthCompare = compareOp(depthCompareOp)
}

func core_vkCmdSetDepthBoundsTestEnable(_ commandBuffer: VkCommandBuffer?, _ depthBoundsTestEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.depthBoundsTest = depthBoundsTestEnable != 0
}

func core_vkCmdSetStencilTestEnable(_ commandBuffer: VkCommandBuffer?, _ stencilTestEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.stencilTest = stencilTestEnable != 0
}

func core_vkCmdSetStencilOp(_ commandBuffer: VkCommandBuffer?, _ faceMask: VkStencilFaceFlags, _ failOp: VkStencilOp, _ passOp: VkStencilOp,
                            _ depthFailOp: VkStencilOp, _ compare: VkCompareOp)
{
  guard let b = unsafe bufferOf(commandBuffer) else { return }
  let ops = StencilOpValues(fail: stencilOperation(failOp), pass: stencilOperation(passOp), depthFail: stencilOperation(depthFailOp),
                            compare: compareOp(compare))
  if faceMask & VK_STENCIL_FACE_FRONT_BIT.rawValue != 0 { b.state.stencilOpFront = ops }
  if faceMask & VK_STENCIL_FACE_BACK_BIT.rawValue != 0 { b.state.stencilOpBack = ops }
}

func core_vkCmdSetRasterizerDiscardEnable(_ commandBuffer: VkCommandBuffer?, _ rasterizerDiscardEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.rasterizerDiscard = rasterizerDiscardEnable != 0
}

func core_vkCmdSetDepthBiasEnable(_ commandBuffer: VkCommandBuffer?, _ depthBiasEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.depthBiasEnable = depthBiasEnable != 0
}

func core_vkCmdSetPrimitiveRestartEnable(_ commandBuffer: VkCommandBuffer?, _ primitiveRestartEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.primitiveRestart = primitiveRestartEnable != 0
}

// MARK: Extended dynamic state 2 and 3

func core_vkCmdSetLogicOpEXT(_ commandBuffer: VkCommandBuffer?, _ logicOp: VkLogicOp) {
  guard let b = unsafe bufferOf(commandBuffer) else { return }
  b.state.logicOp = Int(logicOp.rawValue) < logicOps.count ? logicOps[Int(logicOp.rawValue)] : .copy
}

func core_vkCmdSetPatchControlPointsEXT(_ commandBuffer: VkCommandBuffer?, _ patchControlPoints: UInt32) {
  unsafe bufferOf(commandBuffer)?.fail(VK_ERROR_FEATURE_NOT_PRESENT, "dynamic patch control points")
}

func core_vkCmdSetLogicOpEnableEXT(_ commandBuffer: VkCommandBuffer?, _ logicOpEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.logicOpEnable = logicOpEnable != 0
}

func core_vkCmdSetPolygonModeEXT(_ commandBuffer: VkCommandBuffer?, _ polygonMode: VkPolygonMode) {
  unsafe bufferOf(commandBuffer)?.state.polygonMode = polygonMode == VK_POLYGON_MODE_FILL ? .fill : polygonMode == VK_POLYGON_MODE_LINE ? .line : .point
}

func core_vkCmdSetDepthClampEnableEXT(_ commandBuffer: VkCommandBuffer?, _ depthClampEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.depthClamp = depthClampEnable != 0
}

func core_vkCmdSetSampleMaskEXT(_ commandBuffer: VkCommandBuffer?, _ samples: VkSampleCountFlagBits, _ pSampleMask: UnsafePointer<VkSampleMask>?) {
  guard let b = unsafe bufferOf(commandBuffer), let m = unsafe pSampleMask else { return }
  var mask = unsafe UInt64(m[0])
  if samples.rawValue > 32 { mask |= unsafe UInt64(m[1]) << 32 }
  if samples.rawValue < 64 { mask &= (1 << UInt64(samples.rawValue)) - 1 }
  b.state.sampleMask = mask
}

func core_vkCmdSetAlphaToCoverageEnableEXT(_ commandBuffer: VkCommandBuffer?, _ alphaToCoverageEnable: VkBool32) {
  unsafe bufferOf(commandBuffer)?.state.alphaToCoverage = alphaToCoverageEnable != 0
}

func core_vkCmdSetColorBlendEnableEXT(_ commandBuffer: VkCommandBuffer?, _ firstAttachment: UInt32, _ attachmentCount: UInt32,
                                      _ pColorBlendEnables: UnsafePointer<VkBool32>?)
{
  guard let b = unsafe bufferOf(commandBuffer), let v = unsafe pColorBlendEnables else { return }
  let end = Int(firstAttachment) + Int(attachmentCount)
  while b.state.blendEnable.count < end { b.state.blendEnable.append(nil) }
  for k in 0..<Int(attachmentCount) { b.state.blendEnable[Int(firstAttachment) + k] = unsafe v[k] != 0 }
}

func core_vkCmdSetColorBlendEquationEXT(_ commandBuffer: VkCommandBuffer?, _ firstAttachment: UInt32, _ attachmentCount: UInt32,
                                        _ pColorBlendEquations: UnsafePointer<VkColorBlendEquationEXT>?)
{
  guard let b = unsafe bufferOf(commandBuffer), let v = unsafe pColorBlendEquations else { return }
  let end = Int(firstAttachment) + Int(attachmentCount)
  while b.state.blendEquation.count < end { b.state.blendEquation.append(nil) }
  for k in 0..<Int(attachmentCount) {
    let e = unsafe v[k]
    guard let sc = blendFactor(e.srcColorBlendFactor), let dc = blendFactor(e.dstColorBlendFactor), let co = blendOperation(e.colorBlendOp),
      let sa = blendFactor(e.srcAlphaBlendFactor), let da = blendFactor(e.dstAlphaBlendFactor), let ao = blendOperation(e.alphaBlendOp)
    else {
      b.fail(VK_ERROR_FEATURE_NOT_PRESENT, "a blend factor or operation")
      return
    }
    b.state.blendEquation[Int(firstAttachment) + k] = ColorBlendEquation(srcColor: sc, dstColor: dc, colorOp: co, srcAlpha: sa, dstAlpha: da, alphaOp: ao)
  }
}

func core_vkCmdSetColorWriteMaskEXT(_ commandBuffer: VkCommandBuffer?, _ firstAttachment: UInt32, _ attachmentCount: UInt32,
                                    _ pColorWriteMasks: UnsafePointer<VkColorComponentFlags>?)
{
  guard let b = unsafe bufferOf(commandBuffer), let v = unsafe pColorWriteMasks else { return }
  let end = Int(firstAttachment) + Int(attachmentCount)
  while b.state.writeMask.count < end { b.state.writeMask.append(nil) }
  for k in 0..<Int(attachmentCount) {
    let bits = unsafe v[k]
    var mask = ColorMask(rawValue: 0)
    if bits & VK_COLOR_COMPONENT_R_BIT.rawValue != 0 { mask = mask | .red }
    if bits & VK_COLOR_COMPONENT_G_BIT.rawValue != 0 { mask = mask | .green }
    if bits & VK_COLOR_COMPONENT_B_BIT.rawValue != 0 { mask = mask | .blue }
    if bits & VK_COLOR_COMPONENT_A_BIT.rawValue != 0 { mask = mask | .alpha }
    b.state.writeMask[Int(firstAttachment) + k] = mask
  }
}

// MARK: Sending

extension CommandBufferObject {
  /// One state: sent where the value differs from what the core was last told.
  private func send<T: Equatable>(_ want: T?, _ have: inout T?, _ change: (T) -> DynamicChange) {
    guard let w = want, have != w else { return }
    list.setState(change(w))
    have = w
  }

  /// A colour attachment's value, each sent where it differs.
  private func sendEach<T: Equatable>(_ want: [T?], _ have: inout [T?], _ change: (UInt32, T) -> DynamicChange) {
    while have.count < want.count { have.append(nil) }
    for i in 0..<want.count {
      guard let w = want[i], have[i] != w else { continue }
      list.setState(change(UInt32(i), w))
      have[i] = w
    }
  }

  /// The states of `DynamicStates.extended` that pipeline `p` leaves to commands, where they differ from what the core has.
  func sendExtendedState(_ p: PipelineObject) {
    let d = p.dynamic
    if d.contains(.cullMode) { send(state.cullMode, &sent.cullMode) { .cullMode($0) } }
    if d.contains(.frontFace) { send(state.frontFace, &sent.frontFace) { .frontFace($0) } }
    if d.contains(.primitiveTopology) { send(state.topology, &sent.topology) { .primitiveTopology($0) } }
    if d.contains(.depthTest) { send(state.depthTest, &sent.depthTest) { .depthTest($0) } }
    if d.contains(.depthWrite) { send(state.depthWrite, &sent.depthWrite) { .depthWrite($0) } }
    if d.contains(.depthCompare) { send(state.depthCompare, &sent.depthCompare) { .depthCompare($0) } }
    if d.contains(.depthBoundsTest) { send(state.depthBoundsTest, &sent.depthBoundsTest) { .depthBoundsTest($0) } }
    if d.contains(.stencilTest) { send(state.stencilTest, &sent.stencilTest) { .stencilTest($0) } }
    if d.contains(.stencilOp) {
      // The same operations for both faces go as one command.
      if let f = state.stencilOpFront, let k = state.stencilOpBack, f == k {
        if sent.stencilOpFront != f || sent.stencilOpBack != k {
          list.setState(.stencilOp(.both, fail: f.fail, pass: f.pass, depthFail: f.depthFail, compare: f.compare))
          sent.stencilOpFront = f
          sent.stencilOpBack = k
        }
      } else {
        send(state.stencilOpFront, &sent.stencilOpFront) {
          .stencilOp(.front, fail: $0.fail, pass: $0.pass, depthFail: $0.depthFail, compare: $0.compare)
        }
        send(state.stencilOpBack, &sent.stencilOpBack) {
          .stencilOp(.back, fail: $0.fail, pass: $0.pass, depthFail: $0.depthFail, compare: $0.compare)
        }
      }
    }
    if d.contains(.rasterizerDiscard) { send(state.rasterizerDiscard, &sent.rasterizerDiscard) { .rasterizerDiscard($0) } }
    if d.contains(.depthBiasEnable) { send(state.depthBiasEnable, &sent.depthBiasEnable) { .depthBiasEnable($0) } }
    if d.contains(.primitiveRestart) { send(state.primitiveRestart, &sent.primitiveRestart) { .primitiveRestart($0) } }
    if d.contains(.logicOp) {
      // A pipeline that leaves only the enable to commands has its own operation.
      send(p.logicOpFromCommand ? state.logicOp : p.logicOp, &sent.logicOp) { .logicOp($0) }
    }
    if d.contains(.logicOpEnable) { send(state.logicOpEnable, &sent.logicOpEnable) { .logicOpEnable($0) } }
    if d.contains(.polygonMode) { send(state.polygonMode, &sent.polygonMode) { .polygonMode($0) } }
    if d.contains(.depthClamp) { send(state.depthClamp, &sent.depthClamp) { .depthClamp($0) } }
    if d.contains(.sampleMask) { send(state.sampleMask, &sent.sampleMask) { .sampleMask($0) } }
    if d.contains(.alphaToCoverage) { send(state.alphaToCoverage, &sent.alphaToCoverage) { .alphaToCoverage($0) } }
    if d.contains(.blendEnable) { sendEach(state.blendEnable, &sent.blendEnable) { .blendEnable(first: $0, [$1]) } }
    if d.contains(.blendEquation) { sendEach(state.blendEquation, &sent.blendEquation) { .blendEquation(first: $0, [$1]) } }
    if d.contains(.writeMask) { sendEach(state.writeMask, &sent.writeMask) { .writeMask(first: $0, [$1]) } }
  }
}
