// SPDX-License-Identifier: BSD-3-Clause

// Shader modules, pipeline caches and pipelines (D174 amendment, step 5). A pipeline is made by running each stage
// through the lowering against the pipeline layout (and, for the vertex stage, the vertex input state) and handing the
// result to the core with all the fixed state Vulkan states: depth and stencil, rasterization, multisampling, blend
// for each attachment, the logic op, and which state the pass's commands set. Specialization constants are the
// lowering's: each stage is lowered with its stage's VkSpecializationInfo. What the core's device lacks, it refuses at
// creation; the layer refuses only what Vulkan has and the core has no word for (adjacency topologies, dynamic state
// beyond the core's).

import GPUCore
import TDVulkan
import VulkanLowering

final class ShaderModuleObject: CoreObject {
  let words: [UInt32]
  init(words: [UInt32]) { self.words = words }
}

func core_vkCreateShaderModule(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkShaderModuleCreateInfo>?,
                               _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                               _ pShaderModule: UnsafeMutablePointer<VkShaderModule?>?) -> VkResult
{
  guard let info = unsafe pCreateInfo, let out = unsafe pShaderModule, let code = unsafe info.pointee.pCode else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  let n = unsafe Int(info.pointee.codeSize)
  guard n % 4 == 0, n >= 20 else { return vkErrorInvalidShader }
  var words = [UInt32](repeating: 0, count: n / 4)
  for i in words.indices { words[i] = unsafe code[i] }
  unsafe out.pointee = Handle.make(ShaderModuleObject(words: words))
  return VK_SUCCESS
}

func core_vkDestroyShaderModule(_ device: VkDevice?, _ shaderModule: VkShaderModule?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  unsafe Handle.destroy(shaderModule)
}

// MARK: Pipeline caches

/// A cache that keeps nothing: the core's device caches what it compiles.
final class PipelineCacheObject: CoreObject {}

func core_vkCreatePipelineCache(_ device: VkDevice?, _ pCreateInfo: UnsafePointer<VkPipelineCacheCreateInfo>?,
                                _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                                _ pPipelineCache: UnsafeMutablePointer<VkPipelineCache?>?) -> VkResult
{
  unsafe pPipelineCache?.pointee = Handle.make(PipelineCacheObject())
  return VK_SUCCESS
}

func core_vkDestroyPipelineCache(_ device: VkDevice?, _ pipelineCache: VkPipelineCache?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  unsafe Handle.destroy(pipelineCache)
}

func core_vkGetPipelineCacheData(_ device: VkDevice?, _ pipelineCache: VkPipelineCache?, _ pDataSize: UnsafeMutablePointer<Int>?,
                                 _ pData: UnsafeMutableRawPointer?) -> VkResult
{
  unsafe pDataSize?.pointee = 0
  return VK_SUCCESS
}

func core_vkMergePipelineCaches(_ device: VkDevice?, _ dstCache: VkPipelineCache?, _ srcCacheCount: UInt32,
                                _ pSrcCaches: UnsafePointer<VkPipelineCache?>?) -> VkResult { VK_SUCCESS }

// MARK: Pipelines

final class PipelineObject: CoreObject {
  let gpu: GPUPipeline
  let layout: PipelineLayoutObject?
  let device: DeviceObject
  /// The viewports and scissors a pipeline states, nil where they are dynamic, and how many it draws with.
  var viewports: [Viewport]?
  var scissors: [RenderArea]?
  var viewportCount: UInt32 = 1
  /// The state a pass's commands set in place of the pipeline's.
  var dynamic = DynamicStates()
  var depthStencil = DepthStencilState()
  /// The viewports or scissors are set with a count (vkCmdSetViewportWithCount), so the pipeline draws with as many as were set.
  var viewportsWithCount = false
  var scissorsWithCount = false
  /// The pipeline's own logic operation, which the core is given again as a command where only the enable is dynamic.
  var logicOp: LogicOp = .copy
  /// The operation is dynamic too (vkCmdSetLogicOpEXT), so it is the command buffer's.
  var logicOpFromCommand = false
  /// The vertex bindings' strides are the command buffer's (vkCmdBindVertexBuffers2).
  var dynamicStride = false
  /// Made for a pass with no attachment: it has no core pipeline, and `discards` says whether it discards rasterization.
  var noAttachments = false
  var discards = false
  /// A compute pipeline made for dispatch from a base: its root block carries the base (RootBlock.dispatchBaseOffset).
  var dispatchBase = false
  init(gpu: GPUPipeline, layout: PipelineLayoutObject?, device: DeviceObject) {
    self.gpu = gpu
    self.layout = layout
    self.device = device
  }
}

/// The first structure of `type` in a `pNext` chain.
func findStructure(_ chain: UnsafeRawPointer?, _ type: VkStructureType) -> UnsafeRawPointer? {
  var p = unsafe chain
  while let q = unsafe p {
    if unsafe q.load(as: VkStructureType.self) == type { return unsafe q }
    unsafe p = unsafe q.load(fromByteOffset: 8, as: UnsafeRawPointer?.self)
  }
  return nil
}

/// What a stage asks of its subgroups: the required size of its pNext chain and the full-subgroups flag.
func subgroups(_ s: VkPipelineShaderStageCreateInfo) -> SubgroupRequirement {
  var r = SubgroupRequirement()
  if let q = unsafe findStructure(s.pNext, VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_REQUIRED_SUBGROUP_SIZE_CREATE_INFO) {
    unsafe r.size = q.load(as: VkPipelineShaderStageRequiredSubgroupSizeCreateInfo.self).requiredSubgroupSize
  }
  r.fullSubgroups = unsafe s.flags & VK_PIPELINE_SHADER_STAGE_CREATE_REQUIRE_FULL_SUBGROUPS_BIT.rawValue != 0
  return r
}

func entryName(_ p: UnsafePointer<CChar>?) -> String {
  guard let p = unsafe p else { return "main" }
  var n = 0
  while unsafe p[n] != 0 { n += 1 }
  return unsafe String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self), count: n), as: UTF8.self)
}

func spirvBytes(_ words: [UInt32]) -> [UInt8] {
  var out: [UInt8] = []
  out.reserveCapacity(words.count * 4)
  for w in words {
    out.append(UInt8(truncatingIfNeeded: w))
    out.append(UInt8(truncatingIfNeeded: w >> 8))
    out.append(UInt8(truncatingIfNeeded: w >> 16))
    out.append(UInt8(truncatingIfNeeded: w >> 24))
  }
  return out
}

/// A stage's module, entry point and specialization constants.
func stageOf(_ s: VkPipelineShaderStageCreateInfo) -> (module: ShaderModuleObject, entry: String, spec: [SpecConstant])? {
  guard let m = unsafe Handle.get(s.module, ShaderModuleObject.self) else { return nil }
  return unsafe (m, entryName(unsafe s.pName), specConstants(s))
}

/// The stage's VkSpecializationInfo as the lowering takes it: each map entry's bytes, little-endian, in a value.
func specConstants(_ s: VkPipelineShaderStageCreateInfo) -> [SpecConstant] {
  guard let sp = unsafe s.pSpecializationInfo, let data = unsafe sp.pointee.pData else { return [] }
  var out: [SpecConstant] = []
  for i in 0..<Int(unsafe sp.pointee.mapEntryCount) {
    let e = unsafe sp.pointee.pMapEntries[i]
    let dataSize = unsafe sp.pointee.dataSize
    guard e.size >= 1 && e.size <= 8 && Int(e.offset) + e.size <= dataSize else { continue }
    var v: UInt64 = 0
    for k in 0..<e.size { v |= UInt64(unsafe data.load(fromByteOffset: Int(e.offset) + k, as: UInt8.self)) << UInt64(8 * k) }
    out.append(SpecConstant(id: e.constantID, value: v))
  }
  return out
}

func lowerStage(_ module: ShaderModuleObject, _ stage: ShaderStage, _ entry: String, _ layout: LoweringLayout,
                _ spec: [SpecConstant]) throws(LoweringError) -> [UInt8]
{
  let words = unsafe try CoreDriver.lowering(module.words, stage, entry, layout, spec)
  return spirvBytes(words)
}

func core_vkCreateComputePipelines(_ device: VkDevice?, _ pipelineCache: VkPipelineCache?, _ createInfoCount: UInt32,
                                   _ pCreateInfos: UnsafePointer<VkComputePipelineCreateInfo>?,
                                   _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                                   _ pPipelines: UnsafeMutablePointer<VkPipeline?>?) -> VkResult
{
  guard let d = unsafe Handle.get(device, DeviceObject.self), let infos = unsafe pCreateInfos, let out = unsafe pPipelines else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  var result = VK_SUCCESS
  for i in 0..<Int(createInfoCount) { unsafe out[i] = nil }
  for i in 0..<Int(createInfoCount) {
    let c = unsafe infos[i]
    let flags = unsafe c.flags
    // Pipeline creation cache control: the cache keeps nothing, so a pipeline that asks to fail rather than compile can't be made.
    if flags & VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT.rawValue != 0 {
      if result == VK_SUCCESS { result = VK_PIPELINE_COMPILE_REQUIRED }
      if flags & VK_PIPELINE_CREATE_EARLY_RETURN_ON_FAILURE_BIT.rawValue != 0 { break }
      continue
    }
    guard unsafe c.stage.stage == VK_SHADER_STAGE_COMPUTE_BIT, let layout = unsafe Handle.get(c.layout, PipelineLayoutObject.self),
      let stage = unsafe stageOf(c.stage)
    else {
      if result == VK_SUCCESS { result = VK_ERROR_INITIALIZATION_FAILED }
      if flags & VK_PIPELINE_CREATE_EARLY_RETURN_ON_FAILURE_BIT.rawValue != 0 { break }
      continue
    }
    do throws(LoweringError) {
      // A pipeline made for dispatch from a base numbers its workgroups from the command's base (the lowering adds it).
      var lowering = layout.lowering(robustBuffers: d.robustBufferAccess, robustImages: d.robustImageAccess)
      lowering.dispatchBase = flags & VK_PIPELINE_CREATE_DISPATCH_BASE_BIT.rawValue != 0
      let bytes = try lowerStage(stage.module, .compute, stage.entry, lowering, stage.spec)
      do throws(GPUError) {
        let p = try d.gpu.makeComputePipeline(spirv: bytes, specialization: [], subgroups: unsafe subgroups(c.stage))
        let made = PipelineObject(gpu: p, layout: layout, device: d)
        made.dispatchBase = lowering.dispatchBase
        unsafe out[i] = Handle.make(made)
      } catch {
        if result == VK_SUCCESS { result = vkResult(error) }
      }
    } catch {
      if result == VK_SUCCESS { result = vkResult(error) }
    }
    // EARLY_RETURN_ON_FAILURE: the pipelines after a failed one are not made (their handles are already null).
    if unsafe out[i] == nil && flags & VK_PIPELINE_CREATE_EARLY_RETURN_ON_FAILURE_BIT.rawValue != 0 { break }
  }
  return result
}

func vertexFormat(_ f: VkFormat) -> VertexFormat? {
  if f == VK_FORMAT_R32_SFLOAT { return .r32Float }
  if f == VK_FORMAT_R32G32_SFLOAT { return .rg32Float }
  if f == VK_FORMAT_R32G32B32_SFLOAT { return .rgb32Float }
  if f == VK_FORMAT_R32G32B32A32_SFLOAT { return .rgba32Float }
  if f == VK_FORMAT_R32_UINT { return .r32Uint }
  if f == VK_FORMAT_R32G32_UINT { return .rg32Uint }
  if f == VK_FORMAT_R32G32B32_UINT { return .rgb32Uint }
  if f == VK_FORMAT_R32G32B32A32_UINT { return .rgba32Uint }
  if f == VK_FORMAT_R32_SINT { return .r32Sint }
  if f == VK_FORMAT_R32G32_SINT { return .rg32Sint }
  if f == VK_FORMAT_R32G32B32_SINT { return .rgb32Sint }
  if f == VK_FORMAT_R32G32B32A32_SINT { return .rgba32Sint }
  if f == VK_FORMAT_R8G8B8A8_UNORM { return .rgba8Unorm }
  if f == VK_FORMAT_R8G8_UNORM { return .rg8Unorm }
  if f == VK_FORMAT_R8_UNORM { return .r8Unorm }
  // The 8-bit families of one to four components in RGBA order, each in the order Vulkan numbers them: UNORM, SNORM,
  // USCALED, SSCALED, UINT, SINT (SRGB, the one after, is not a vertex format).
  let modes: [ByteMode] = [.unorm, .snorm, .uscaled, .sscaled, .uint, .sint]
  let families: [(first: UInt32, components: Int)] = [(9, 1), (16, 2), (23, 3), (37, 4)]
  for family in families where f.rawValue >= family.first && f.rawValue < family.first + 6 {
    return .byteComponents(family.components, modes[Int(f.rawValue - family.first)])
  }
  return nil
}

// Mapped state.

private let blendFactors: [BlendingFactor] = [
  .zero, .one, .srcColor, .oneMinusSrcColor, .dstColor, .oneMinusDstColor, .srcAlpha, .oneMinusSrcAlpha, .dstAlpha, .oneMinusDstAlpha,
  .constantColor, .oneMinusConstantColor, .constantAlpha, .oneMinusConstantAlpha, .srcAlphaSaturate, .src1Color, .oneMinusSrc1Color,
  .src1Alpha, .oneMinusSrc1Alpha,
]
private let blendOps: [BlendOp] = [.add, .subtract, .reverseSubtract, .min, .max]
private let stencilOps: [StencilOp] = [
  .keep, .zero, .replace, .incrementClamp, .decrementClamp, .invert, .incrementWrap, .decrementWrap,
]
let logicOps: [LogicOp] = [
  .clear, .and, .andReverse, .copy, .andInverted, .noop, .xor, .or, .nor, .equivalent, .invert, .orReverse, .copyInverted, .orInverted,
  .nand, .set,
]

func blendFactor(_ f: VkBlendFactor) -> BlendingFactor? { Int(f.rawValue) < blendFactors.count ? blendFactors[Int(f.rawValue)] : nil }
func blendOperation(_ o: VkBlendOp) -> BlendOp? { Int(o.rawValue) < blendOps.count ? blendOps[Int(o.rawValue)] : nil }
func stencilOperation(_ o: VkStencilOp) -> StencilOp { Int(o.rawValue) < stencilOps.count ? stencilOps[Int(o.rawValue)] : .keep }

func stencilFace(_ s: VkStencilOpState) -> StencilFaceState {
  StencilFaceState(failOp: stencilOperation(s.failOp), passOp: stencilOperation(s.passOp), depthFailOp: stencilOperation(s.depthFailOp),
                   compare: compareOp(s.compareOp), compareMask: s.compareMask, writeMask: s.writeMask, reference: s.reference)
}

/// The core's blend of one attachment: the state as stated, or (where the device has no general blend) source alpha over
/// when only the alpha's source factor is the colour's, which is what a device without general blends has always drawn.
func colorBlend(_ a: VkPipelineColorBlendAttachmentState, general: Bool, keepEquation: Bool = false) -> ColorBlendAttachment? {
  var mask = ColorMask(rawValue: 0)
  if a.colorWriteMask & VK_COLOR_COMPONENT_R_BIT.rawValue != 0 { mask = mask | .red }
  if a.colorWriteMask & VK_COLOR_COMPONENT_G_BIT.rawValue != 0 { mask = mask | .green }
  if a.colorWriteMask & VK_COLOR_COMPONENT_B_BIT.rawValue != 0 { mask = mask | .blue }
  if a.colorWriteMask & VK_COLOR_COMPONENT_A_BIT.rawValue != 0 { mask = mask | .alpha }
  if a.blendEnable == 0 {
    // A pipeline that leaves only the enable to commands keeps its equation for the draws that switch it on.
    if keepEquation, let sc = blendFactor(a.srcColorBlendFactor), let dc = blendFactor(a.dstColorBlendFactor),
      let co = blendOperation(a.colorBlendOp), let sa = blendFactor(a.srcAlphaBlendFactor), let da = blendFactor(a.dstAlphaBlendFactor),
      let ao = blendOperation(a.alphaBlendOp)
    {
      return ColorBlendAttachment(enabled: false, srcColor: sc, dstColor: dc, colorOp: co, srcAlpha: sa, dstAlpha: da, alphaOp: ao, writeMask: mask)
    }
    return ColorBlendAttachment(writeMask: mask)
  }
  guard let sc = blendFactor(a.srcColorBlendFactor), let dc = blendFactor(a.dstColorBlendFactor), let co = blendOperation(a.colorBlendOp),
    let sa = blendFactor(a.srcAlphaBlendFactor), let da = blendFactor(a.dstAlphaBlendFactor), let ao = blendOperation(a.alphaBlendOp)
  else { return nil }
  var b = ColorBlendAttachment(enabled: true, srcColor: sc, dstColor: dc, colorOp: co, srcAlpha: sa, dstAlpha: da, alphaOp: ao, writeMask: mask)
  if !general && b.srcColor == .srcAlpha && b.dstColor == .oneMinusSrcAlpha && b.colorOp == .add && b.srcAlpha == .srcAlpha
    && b.dstAlpha == .oneMinusSrcAlpha && b.alphaOp == .add && mask == .all
  {
    b = .alphaOver
  }
  return b
}

func primitiveTopology(_ t: VkPrimitiveTopology) -> PrimitiveTopology? {
  if t == VK_PRIMITIVE_TOPOLOGY_POINT_LIST { return .pointList }
  if t == VK_PRIMITIVE_TOPOLOGY_LINE_LIST { return .lineList }
  if t == VK_PRIMITIVE_TOPOLOGY_LINE_STRIP { return .lineStrip }
  if t == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST { return .triangleList }
  if t == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP { return .triangleStrip }
  if t == VK_PRIMITIVE_TOPOLOGY_TRIANGLE_FAN { return .triangleFan }
  if t == VK_PRIMITIVE_TOPOLOGY_PATCH_LIST { return .patchList }
  return nil
}

/// The core's state for a Vulkan dynamic state, where it is a bit of `DynamicStates` (the viewport and scissor, their counts and the
/// vertex strides are the layer's own).
func coreDynamicState(_ s: VkDynamicState) -> DynamicStates? {
  if s == VK_DYNAMIC_STATE_LINE_WIDTH { return .lineWidth }
  if s == VK_DYNAMIC_STATE_DEPTH_BIAS { return .depthBias }
  if s == VK_DYNAMIC_STATE_BLEND_CONSTANTS { return .blendConstants }
  if s == VK_DYNAMIC_STATE_DEPTH_BOUNDS { return .depthBounds }
  if s == VK_DYNAMIC_STATE_STENCIL_COMPARE_MASK { return .stencilCompareMask }
  if s == VK_DYNAMIC_STATE_STENCIL_WRITE_MASK { return .stencilWriteMask }
  if s == VK_DYNAMIC_STATE_STENCIL_REFERENCE { return .stencilReference }
  if s == VK_DYNAMIC_STATE_CULL_MODE { return .cullMode }
  if s == VK_DYNAMIC_STATE_FRONT_FACE { return .frontFace }
  if s == VK_DYNAMIC_STATE_PRIMITIVE_TOPOLOGY { return .primitiveTopology }
  if s == VK_DYNAMIC_STATE_DEPTH_TEST_ENABLE { return .depthTest }
  if s == VK_DYNAMIC_STATE_DEPTH_WRITE_ENABLE { return .depthWrite }
  if s == VK_DYNAMIC_STATE_DEPTH_COMPARE_OP { return .depthCompare }
  if s == VK_DYNAMIC_STATE_DEPTH_BOUNDS_TEST_ENABLE { return .depthBoundsTest }
  if s == VK_DYNAMIC_STATE_STENCIL_TEST_ENABLE { return .stencilTest }
  if s == VK_DYNAMIC_STATE_STENCIL_OP { return .stencilOp }
  if s == VK_DYNAMIC_STATE_RASTERIZER_DISCARD_ENABLE { return .rasterizerDiscard }
  if s == VK_DYNAMIC_STATE_DEPTH_BIAS_ENABLE { return .depthBiasEnable }
  if s == VK_DYNAMIC_STATE_PRIMITIVE_RESTART_ENABLE { return .primitiveRestart }
  if s == VK_DYNAMIC_STATE_LOGIC_OP_EXT { return .logicOp }
  if s == VK_DYNAMIC_STATE_LOGIC_OP_ENABLE_EXT { return .logicOpEnable }
  if s == VK_DYNAMIC_STATE_POLYGON_MODE_EXT { return .polygonMode }
  if s == VK_DYNAMIC_STATE_DEPTH_CLAMP_ENABLE_EXT { return .depthClamp }
  if s == VK_DYNAMIC_STATE_SAMPLE_MASK_EXT { return .sampleMask }
  if s == VK_DYNAMIC_STATE_ALPHA_TO_COVERAGE_ENABLE_EXT { return .alphaToCoverage }
  if s == VK_DYNAMIC_STATE_COLOR_BLEND_ENABLE_EXT { return .blendEnable }
  if s == VK_DYNAMIC_STATE_COLOR_BLEND_EQUATION_EXT { return .blendEquation }
  if s == VK_DYNAMIC_STATE_COLOR_WRITE_MASK_EXT { return .writeMask }
  return nil
}

func core_vkCreateGraphicsPipelines(_ device: VkDevice?, _ pipelineCache: VkPipelineCache?, _ createInfoCount: UInt32,
                                    _ pCreateInfos: UnsafePointer<VkGraphicsPipelineCreateInfo>?,
                                    _ pAllocator: UnsafePointer<VkAllocationCallbacks>?,
                                    _ pPipelines: UnsafeMutablePointer<VkPipeline?>?) -> VkResult
{
  guard let d = unsafe Handle.get(device, DeviceObject.self), let infos = unsafe pCreateInfos, let out = unsafe pPipelines else {
    return VK_ERROR_INITIALIZATION_FAILED
  }
  var result = VK_SUCCESS
  for i in 0..<Int(createInfoCount) { unsafe out[i] = nil }
  for i in 0..<Int(createInfoCount) {
    let flags = unsafe infos[i].flags
    // Pipeline creation cache control: the cache keeps nothing, so a pipeline that asks to fail rather than compile can't be made.
    let r = flags & VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT.rawValue != 0
      ? VK_PIPELINE_COMPILE_REQUIRED : unsafe makeGraphicsPipeline(d, infos + i, out + i)
    if r != VK_SUCCESS && result == VK_SUCCESS { result = r }
    // EARLY_RETURN_ON_FAILURE: the pipelines after a failed one are not made (their handles are null).
    if r != VK_SUCCESS && flags & VK_PIPELINE_CREATE_EARLY_RETURN_ON_FAILURE_BIT.rawValue != 0 { break }
  }
  return result
}

/// A fragment shader that does nothing, for a pipeline that states none.
func emptyFragmentModule() -> ShaderModuleObject {
  ShaderModuleObject(words: [
  0x0723_0203, 0x0001_0000, 0, 5, 0,
  (2 << 16) | 17, 1,  // OpCapability Shader
  (3 << 16) | 14, 0, 1,  // OpMemoryModel Logical GLSL450
  (5 << 16) | 15, 4, 1, 0x6e69_616d, 0,  // OpEntryPoint Fragment %1 "main"
  (3 << 16) | 16, 1, 7,  // OpExecutionMode %1 OriginUpperLeft
  (2 << 16) | 19, 2,  // %2 = OpTypeVoid
  (3 << 16) | 33, 3, 2,  // %3 = OpTypeFunction %2
  (5 << 16) | 54, 2, 1, 0, 3,  // %1 = OpFunction
  (2 << 16) | 248, 4,  // OpLabel
  (1 << 16) | 253,  // OpReturn
  (1 << 16) | 56,  // OpFunctionEnd
  ])
}

typealias LoweredStage = (module: ShaderModuleObject, entry: String, spec: [SpecConstant])

func makeGraphicsPipeline(_ d: DeviceObject, _ pInfo: UnsafePointer<VkGraphicsPipelineCreateInfo>,
                          _ pOut: UnsafeMutablePointer<VkPipeline?>) -> VkResult
{
  let c = unsafe pInfo.pointee
  guard let layout = unsafe Handle.get(c.layout, PipelineLayoutObject.self) else { return VK_ERROR_INITIALIZATION_FAILED }
  let features = d.gpu.limits.features

  // The stages: vertex and fragment, and the tessellation and geometry stages where the core has them.
  var vertex: LoweredStage?
  var fragment: LoweredStage?
  var geometry: LoweredStage?
  var tessControl: LoweredStage?
  var tessEval: LoweredStage?
  for k in unsafe 0..<Int(c.stageCount) {
    let s = unsafe c.pStages[k]
    if unsafe s.stage == VK_SHADER_STAGE_VERTEX_BIT { vertex = unsafe stageOf(s) } else if unsafe s.stage == VK_SHADER_STAGE_FRAGMENT_BIT {
      fragment = unsafe stageOf(s)
    } else if unsafe s.stage == VK_SHADER_STAGE_GEOMETRY_BIT { geometry = unsafe stageOf(s) } else if unsafe s.stage
      == VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT
    {
      tessControl = unsafe stageOf(s)
    } else if unsafe s.stage == VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT { tessEval = unsafe stageOf(s) } else {
      say("unsupported: a pipeline stage but vertex, fragment, geometry and tessellation")
      return VK_ERROR_FEATURE_NOT_PRESENT
    }
  }
  guard let vertex else {
    say("unsupported: a graphics pipeline without a vertex stage")
    return VK_ERROR_FEATURE_NOT_PRESENT
  }
  // A pipeline with no fragment stage draws no colour: the core has the stage a pass runs, so it gets one that does nothing.
  let fragmentStage = fragment ?? (module: emptyFragmentModule(), entry: "main", spec: [])

  // Whether the bindings' strides are the commands' (the lowering reads them from the root block).
  var dynamicStride = false
  if let dy = unsafe c.pDynamicState {
    for k in 0..<Int(unsafe dy.pointee.dynamicStateCount) where unsafe dy.pointee.pDynamicStates[k] == VK_DYNAMIC_STATE_VERTEX_INPUT_BINDING_STRIDE {
      dynamicStride = true
    }
  }
  if dynamicStride && !features.dynamicStates.contains(.state1) {
    say("unsupported: the dynamic state \(VK_DYNAMIC_STATE_VERTEX_INPUT_BINDING_STRIDE.rawValue)")
    return VK_ERROR_FEATURE_NOT_PRESENT
  }

  // The vertex input state becomes the lowering's vertex bindings and attributes.
  var lowering = layout.lowering
  lowering.robustBuffers = d.robustBufferAccess
  lowering.robustImages = d.robustImageAccess
  if let vi = unsafe c.pVertexInputState {
    for k in 0..<Int(unsafe vi.pointee.vertexBindingDescriptionCount) {
      let b = unsafe vi.pointee.pVertexBindingDescriptions[k]
      if b.binding >= UInt32(RootBlockLimits.vertexBuffers) {
        say("unsupported: a vertex binding past \(RootBlockLimits.vertexBuffers)")
        return VK_ERROR_FEATURE_NOT_PRESENT
      }
      lowering.vertexBindings.append(VertexBinding(binding: b.binding, stride: b.stride,
                                                    perInstance: b.inputRate == VK_VERTEX_INPUT_RATE_INSTANCE,
                                                    dynamicStride: dynamicStride))
    }
    for k in 0..<Int(unsafe vi.pointee.vertexAttributeDescriptionCount) {
      let a = unsafe vi.pointee.pVertexAttributeDescriptions[k]
      guard let f = vertexFormat(a.format) else {
        say("unsupported: a vertex attribute of format \(a.format.rawValue)")
        return VK_ERROR_FEATURE_NOT_PRESENT
      }
      lowering.vertexAttributes.append(VertexAttribute(location: a.location, binding: a.binding, format: f, offset: a.offset))
    }
  }

  // Input assembly and tessellation.
  var topology = PrimitiveTopology.triangleList
  var restart = false
  if let ia = unsafe c.pInputAssemblyState {
    guard let t = unsafe primitiveTopology(ia.pointee.topology) else {
      say("unsupported: a primitive topology of \(unsafe ia.pointee.topology.rawValue)")
      return VK_ERROR_FEATURE_NOT_PRESENT
    }
    topology = t
    // Restart of a list is valid only with primitiveTopologyListRestart, which the layer doesn't report: the core refuses
    // it, so it is dropped (a list draws as though restart were off) rather than refusing a pipeline Vulkan leaves undefined.
    let list = t == .triangleList || t == .lineList || t == .pointList || t == .patchList
    restart = unsafe ia.pointee.primitiveRestartEnable != 0 && !list
  }
  var patchPoints: UInt32 = 0
  if topology == .patchList, let ts = unsafe c.pTessellationState { patchPoints = unsafe ts.pointee.patchControlPoints }

  // Rasterization.
  var raster = RasterizationState()
  if let r = unsafe c.pRasterizationState {
    let s = unsafe r.pointee
    raster.cull = unsafe s.cullMode == VK_CULL_MODE_NONE.rawValue ? .none
      : s.cullMode == VK_CULL_MODE_FRONT_BIT.rawValue ? .front : s.cullMode == VK_CULL_MODE_BACK_BIT.rawValue ? .back : .frontAndBack
    raster.frontFace = unsafe s.frontFace == VK_FRONT_FACE_CLOCKWISE ? .clockwise : .counterClockwise
    raster.polygonMode = unsafe s.polygonMode == VK_POLYGON_MODE_FILL ? .fill : s.polygonMode == VK_POLYGON_MODE_LINE ? .line : .point
    raster.depthBias = unsafe s.depthBiasEnable != 0
    raster.depthBiasConstant = unsafe s.depthBiasConstantFactor
    raster.depthBiasClamp = unsafe s.depthBiasClamp
    raster.depthBiasSlope = unsafe s.depthBiasSlopeFactor
    raster.depthClamp = unsafe s.depthClampEnable != 0
    raster.lineWidth = unsafe s.lineWidth
    raster.rasterizerDiscard = unsafe s.rasterizerDiscardEnable != 0
  }

  // The states of what rasterization produces (viewports, samples, depth, stencil and blend) are ignored by a pipeline that discards it
  // for good, and their pointers needn't be valid.
  var discardIsDynamic = false
  if let dy = unsafe c.pDynamicState {
    for k in 0..<Int(unsafe dy.pointee.dynamicStateCount) where unsafe dy.pointee.pDynamicStates[k] == VK_DYNAMIC_STATE_RASTERIZER_DISCARD_ENABLE {
      discardIsDynamic = true
    }
  }
  let rasterizes = !raster.rasterizerDiscard || discardIsDynamic

  // Multisampling.
  var multisample = MultisampleState()
  if rasterizes, let ms = unsafe c.pMultisampleState {
    let s = unsafe ms.pointee
    multisample.samples = unsafe s.rasterizationSamples.rawValue
    multisample.alphaToCoverage = unsafe s.alphaToCoverageEnable != 0
    multisample.alphaToOne = unsafe s.alphaToOneEnable != 0
    multisample.sampleShading = unsafe s.sampleShadingEnable != 0
    multisample.minSampleShading = unsafe s.minSampleShading
    if let mask = unsafe s.pSampleMask {
      multisample.sampleMask = unsafe UInt64(mask[0]) | (s.rasterizationSamples.rawValue > 32 ? UInt64(mask[1]) << 32 : 0)
      if multisample.samples < 64 { multisample.sampleMask &= (1 << UInt64(multisample.samples)) - 1 }
    } else if multisample.samples < 64 {
      multisample.sampleMask = (1 << UInt64(multisample.samples)) - 1
    }
  }

  // Dynamic state, and the viewport and scissor a pipeline states.
  var dynamicViewport = false
  var dynamicScissor = false
  var viewportsWithCount = false
  var scissorsWithCount = false
  var dynamic = DynamicStates()
  if let dy = unsafe c.pDynamicState {
    for k in 0..<Int(unsafe dy.pointee.dynamicStateCount) {
      let s = unsafe dy.pointee.pDynamicStates[k]
      if s == VK_DYNAMIC_STATE_VIEWPORT { dynamicViewport = true } else if s == VK_DYNAMIC_STATE_SCISSOR { dynamicScissor = true } else if s
        == VK_DYNAMIC_STATE_VIEWPORT_WITH_COUNT
      {
        dynamicViewport = true
        viewportsWithCount = true
      } else if s == VK_DYNAMIC_STATE_SCISSOR_WITH_COUNT {
        dynamicScissor = true
        scissorsWithCount = true
      } else if s == VK_DYNAMIC_STATE_VERTEX_INPUT_BINDING_STRIDE {
        // Found above.
      } else if let bit = coreDynamicState(s) {
        if !(bit & .extended).isSubset(of: features.dynamicStates) {
          say("unsupported: the dynamic state \(s.rawValue)")
          return VK_ERROR_FEATURE_NOT_PRESENT
        }
        dynamic = dynamic | bit
      } else {
        say("unsupported: the dynamic state \(s.rawValue)")
        return VK_ERROR_FEATURE_NOT_PRESENT
      }
    }
  }
  var viewports: [Viewport]?
  var scissors: [RenderArea]?
  var viewportCount: UInt32 = 1
  if rasterizes, let vs = unsafe c.pViewportState {
    // The core's device refuses more viewports than it has, at creation.
    viewportCount = unsafe max(vs.pointee.viewportCount, 1)
    // A count the commands give is up to what the device has.
    if viewportsWithCount || scissorsWithCount {
      viewportCount = features.multiViewport ? max(d.gpu.limits.maxViewports, 1) : 1
    }
    if !dynamicViewport, let v = unsafe vs.pointee.pViewports {
      viewports = unsafe (0..<Int(vs.pointee.viewportCount)).map { unsafe viewport(v[$0]) }
    }
    if !dynamicScissor, let s = unsafe vs.pointee.pScissors {
      scissors = unsafe (0..<Int(vs.pointee.scissorCount)).map { unsafe renderArea(s[$0]) }
    }
  }

  // The targets: the render pass's subpass, or dynamic rendering's.
  var formats: [PixelFormat] = []
  var depthFormat: PixelFormat?
  var viewMask: UInt32 = 0
  if let pass = unsafe Handle.get(c.renderPass, RenderPassObject.self) {
    guard let t = pass.targets(Int(unsafe c.subpass)) else { return VK_ERROR_INITIALIZATION_FAILED }
    formats = t.colorFormats
    depthFormat = t.depthStencilFormat
    viewMask = t.viewMask
  } else if let ri = unsafe findStructure(c.pNext, VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO) {
    let info = unsafe ri.load(as: VkPipelineRenderingCreateInfo.self)
    viewMask = unsafe info.viewMask
    for k in unsafe 0..<Int(info.colorAttachmentCount) {
      if unsafe info.pColorAttachmentFormats[k] == VK_FORMAT_UNDEFINED {
        formats.append(holeFormat)
        continue
      }
      guard let f = pixelFormat(unsafe info.pColorAttachmentFormats[k]) else {
        say("unsupported: a colour attachment of format \(unsafe info.pColorAttachmentFormats[k].rawValue)")
        return VK_ERROR_FORMAT_NOT_SUPPORTED
      }
      formats.append(f)
    }
    if unsafe info.depthAttachmentFormat != VK_FORMAT_UNDEFINED { depthFormat = unsafe pixelFormat(info.depthAttachmentFormat) } else if unsafe info
      .stencilAttachmentFormat != VK_FORMAT_UNDEFINED
    {
      depthFormat = unsafe pixelFormat(info.stencilAttachmentFormat)
    }
  }
  // (With neither a render pass nor dynamic rendering's formats, the pipeline renders to no attachment.)
  lowering.multiview = viewMask != 0

  // A pipeline of no attachment that discards rasterization draws nothing the core can keep, so one for a pass with no attachment is made without
  // the core: it is not compiled, and a draw with it, in such a pass, is skipped. One that rasterizes is the core's, which draws it in a pass
  // of a colour target of its own (its fragment shader stores through memory).
  if formats.isEmpty && depthFormat == nil && raster.rasterizerDiscard && !discardIsDynamic {
    let o = PipelineObject(gpu: GPUPipeline(handle: 0, kind: .graphics), layout: layout, device: d)
    o.noAttachments = true
    o.discards = raster.rasterizerDiscard
    unsafe pOut.pointee = Handle.make(o)
    return VK_SUCCESS
  }

  // Depth and stencil: only where the pass has the attachment.
  var depthStencil = DepthStencilState()
  if depthFormat != nil, rasterizes, let ds = unsafe c.pDepthStencilState {
    let s = unsafe ds.pointee
    depthStencil = unsafe DepthStencilState(
      depthTest: s.depthTestEnable != 0, depthWrite: s.depthWriteEnable != 0, depthCompare: compareOp(s.depthCompareOp),
      depthBoundsTest: s.depthBoundsTestEnable != 0, minDepthBounds: s.minDepthBounds, maxDepthBounds: s.maxDepthBounds,
      stencilTest: s.stencilTestEnable != 0, front: stencilFace(s.front), back: stencilFace(s.back))
  }

  // What commands set, the pipeline's value doesn't count: a test it states for an attachment the pass lacks is not a contradiction.
  if dynamic.contains(.depthTest) { depthStencil.depthTest = false }
  if dynamic.contains(.depthWrite) { depthStencil.depthWrite = false }
  if dynamic.contains(.depthBoundsTest) { depthStencil.depthBoundsTest = false }
  if dynamic.contains(.stencilTest) { depthStencil.stencilTest = false }
  // The core's logic operation is one state; Vulkan's enable and operation are two. A pipeline that leaves only the enable to
  // commands has its own operation sent as a command (`PipelineObject.logicOp`).
  let logicOpFromCommand = dynamic.contains(.logicOp)
  if dynamic.contains(.logicOpEnable) { dynamic = dynamic | .logicOp }

  // Blend: each attachment's, the logic op and the constants.
  var blends: [ColorBlendAttachment]?
  var logic: LogicOp?
  var staticLogicOp = LogicOp.copy
  var constants = BlendConstants()
  if !formats.isEmpty, rasterizes, let cb = unsafe c.pColorBlendState {
    staticLogicOp = unsafe Int(cb.pointee.logicOp.rawValue) < logicOps.count ? logicOps[Int(cb.pointee.logicOp.rawValue)] : .copy
    if unsafe cb.pointee.logicOpEnable != 0 { logic = staticLogicOp }
    var list: [ColorBlendAttachment] = []
    for k in 0..<Int(unsafe cb.pointee.attachmentCount) {
      let keep = dynamic.contains(.blendEnable) && !dynamic.contains(.blendEquation)
      guard let b = unsafe colorBlend(cb.pointee.pAttachments[k], general: features.generalBlend, keepEquation: keep) else {
        say("unsupported: a blend factor or operation")
        return VK_ERROR_FEATURE_NOT_PRESENT
      }
      list.append(b)
    }
    blends = list.isEmpty ? nil : list
    let k = unsafe cb.pointee.blendConstants
    constants = BlendConstants(red: k.0, green: k.1, blue: k.2, alpha: k.3)
  }

  // The stages, lowered. The fragment stage reads no vertex input.
  do throws(LoweringError) {
    let v = try lowerStage(vertex.module, .vertex, vertex.entry, lowering, vertex.spec)
    var forLater = lowering
    forLater.vertexBindings = []
    forLater.vertexAttributes = []
    let f = try lowerStage(fragmentStage.module, .fragment, fragmentStage.entry, forLater, fragmentStage.spec)
    var g: [UInt8]?
    var tc: [UInt8]?
    var te: [UInt8]?
    if let geometry { g = try lowerStage(geometry.module, .geometry, geometry.entry, forLater, geometry.spec) }
    if let tessControl { tc = try lowerStage(tessControl.module, .tessellationControl, tessControl.entry, forLater, tessControl.spec) }
    if let tessEval { te = try lowerStage(tessEval.module, .tessellationEvaluation, tessEval.entry, forLater, tessEval.spec) }
    var descriptor = GraphicsPipelineDescriptor(
      vertex: v, fragment: f, colorFormats: formats, blend: .opaque, topology: topology, depthStencilFormat: depthFormat,
      depthStencil: depthStencil, rasterization: raster, multisample: multisample, attachmentBlends: blends, logicOp: logic,
      blendConstants: constants, dynamic: dynamic, primitiveRestart: restart, patchControlPoints: patchPoints, geometry: g,
      tessellationControl: tc, tessellationEvaluation: te, viewMask: viewMask, viewportCount: viewportCount)
    // One attachment's blend states every attachment, as Vulkan's own count does for all but a pipeline of one.
    if let b = descriptor.attachmentBlends, b.count != formats.count && b.count != 1 { descriptor.attachmentBlends = nil }
    do throws(GPUError) {
      let p = try d.gpu.makeGraphicsPipeline(descriptor)
      let o = PipelineObject(gpu: p, layout: layout, device: d)
      o.viewports = viewports
      o.scissors = scissors
      o.viewportCount = viewportCount
      o.dynamic = dynamic
      o.viewportsWithCount = viewportsWithCount
      o.scissorsWithCount = scissorsWithCount
      o.dynamicStride = dynamicStride
      o.logicOp = staticLogicOp
      o.logicOpFromCommand = logicOpFromCommand
      o.depthStencil = depthStencil
      unsafe pOut.pointee = Handle.make(o)
    } catch { return vkResult(error) }
  } catch { return vkResult(error) }
  return VK_SUCCESS
}

func core_vkDestroyPipeline(_ device: VkDevice?, _ pipeline: VkPipeline?, _ pAllocator: UnsafePointer<VkAllocationCallbacks>?) {
  guard let p = unsafe Handle.get(pipeline, PipelineObject.self) else { return }
  p.device.gpu.destroy(p.gpu)
  unsafe Handle.destroy(pipeline)
}
