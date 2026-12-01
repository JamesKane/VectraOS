// SPDX-License-Identifier: BSD-3-Clause

// The SPIR-V a Vulkan 1.3 device takes that earlier ones didn't: OpTerminateInvocation, the integer dot products, a Workgroup
// variable with an OpConstantNull initializer, and the Vulkan memory model's access operands. Each is lowered, and the compute ones
// run on the IR interpreter, as lowered and after the passes, against CPU references.

import ShaderCompiler
import ShaderTestKit
import Testing

@Suite struct Vulkan13Tests {
  // MARK: OpTerminateInvocation

  static let terminate = """
    OpCapability Shader
    OpExtension "SPV_KHR_terminate_invocation"
    OpMemoryModel Logical GLSL450
    OpEntryPoint Fragment %main "main" %c0 %fc
    OpExecutionMode %main OriginUpperLeft
    OpDecorate %c0 Location 0
    OpDecorate %fc BuiltIn FragCoord
    \(Corpus.prelude)
    %ptr_out_v4 = OpTypePointer Output %v4float
    %ptr_in_v4 = OpTypePointer Input %v4float
    %ptr_in_float = OpTypePointer Input %float
    %c0 = OpVariable %ptr_out_v4 Output
    %fc = OpVariable %ptr_in_v4 Input
    %main = OpFunction %void None %fn
    %entry = OpLabel
    %pfx = OpAccessChain %ptr_in_float %fc %u0
    %fx = OpLoad %float %pfx
    %first = OpFOrdLessThan %bool %fx %f1
    OpSelectionMerge %cont None
    OpBranchConditional %first %term %cont
    %term = OpLabel
    OpTerminateInvocation
    %cont = OpLabel
    %col = OpLoad %v4float %fc
    OpStore %c0 %col
    OpReturn
    OpFunctionEnd
    """

  @Test func terminateInvocationEndsTheInvocationAsKillDoes() throws {
    let ir = try lowered(Self.terminate)
    #expect(ir.text.firstRange(of: "kill") != nil)
    // The kill of the same shader written as OpKill lowers to the same module.
    let killed = Self.terminate.replacingOccurrences(of: "OpTerminateInvocation", with: "OpKill")
      .replacingOccurrences(of: "OpExtension \"SPV_KHR_terminate_invocation\"\n", with: "")
    #expect(try lowered(killed).text == ir.text)
  }

  @Test func terminateInvocationIsForFragmentShaders() throws {
    let compute = """
      OpCapability Shader
      OpMemoryModel Logical GLSL450
      OpEntryPoint GLCompute %main "main"
      OpExecutionMode %main LocalSize 1 1 1
      \(Corpus.prelude)
      %main = OpFunction %void None %fn
      %entry = OpLabel
      OpTerminateInvocation
      OpFunctionEnd
      """
    #expect(throws: CompileError.self) { _ = try lowered(compute) }
  }

  // MARK: Integer dot products

  /// out[5 i + k] for k in 0..<5: OpUDot, OpSDot and OpSUDot of the packed words a = in[i] and b = in[64 + i], and the saturating
  /// OpUDotAccSat and OpSDotAccSat with c = in[128 + i] as the accumulator. The outputs follow the 192 input words.
  static let dot = """
    OpCapability Shader
    OpCapability DotProduct
    OpCapability DotProductInput4x8BitPacked
    OpExtension "SPV_KHR_integer_dot_product"
    OpMemoryModel Logical GLSL450
    OpEntryPoint GLCompute %main "main" %gid
    OpExecutionMode %main LocalSize 64 1 1
    OpDecorate %gid BuiltIn GlobalInvocationId
    OpDecorate %uarr ArrayStride 4
    OpMemberDecorate %B 0 Offset 0
    OpDecorate %B Block
    OpDecorate %buf DescriptorSet 0
    OpDecorate %buf Binding 0
    \(Corpus.prelude)
    %u5 = OpConstant %uint 5
    %u128 = OpConstant %uint 128
    %u192 = OpConstant %uint 192
    %u6 = OpConstant %uint 6
    %u7 = OpConstant %uint 7
    %gid = OpVariable %ptr_in_v3uint Input
    %uarr = OpTypeRuntimeArray %uint
    %B = OpTypeStruct %uarr
    %ptr_sb_B = OpTypePointer StorageBuffer %B
    %buf = OpVariable %ptr_sb_B StorageBuffer
    %main = OpFunction %void None %fn
    %entry = OpLabel
    %px = OpAccessChain %ptr_in_uint %gid %u0
    %i = OpLoad %uint %px
    %pa = OpAccessChain %ptr_sb_uint %buf %u0 %i
    %a = OpLoad %uint %pa
    %ib = OpIAdd %uint %i %u64
    %pb = OpAccessChain %ptr_sb_uint %buf %u0 %ib
    %b = OpLoad %uint %pb
    %ic = OpIAdd %uint %i %u128
    %pc = OpAccessChain %ptr_sb_uint %buf %u0 %ic
    %c = OpLoad %uint %pc
    %ci = OpBitcast %int %c
    %r0 = OpUDot %uint %a %b 0
    %r1i = OpSDot %int %a %b 0
    %r1 = OpBitcast %uint %r1i
    %r2i = OpSUDot %int %a %b 0
    %r2 = OpBitcast %uint %r2i
    %r3 = OpUDotAccSat %uint %a %b %c 0
    %r4i = OpSDotAccSat %int %a %b %ci 0
    %r4 = OpBitcast %uint %r4i
    %m = OpIMul %uint %i %u5
    %o = OpIAdd %uint %m %u192
    %p0 = OpAccessChain %ptr_sb_uint %buf %u0 %o
    OpStore %p0 %r0
    %o1 = OpIAdd %uint %o %u1
    %p1 = OpAccessChain %ptr_sb_uint %buf %u0 %o1
    OpStore %p1 %r1
    %o2 = OpIAdd %uint %o %u2
    %p2 = OpAccessChain %ptr_sb_uint %buf %u0 %o2
    OpStore %p2 %r2
    %o3 = OpIAdd %uint %o %u3
    %p3 = OpAccessChain %ptr_sb_uint %buf %u0 %o3
    OpStore %p3 %r3
    %o4 = OpIAdd %uint %o %u4
    %p4 = OpAccessChain %ptr_sb_uint %buf %u0 %o4
    OpStore %p4 %r4
    OpReturn
    OpFunctionEnd
    """

  @Test func integerDotProductsArePlainArithmeticWithSaturatingAccumulators() throws {
    func byte(_ x: UInt32, _ k: Int) -> UInt8 { UInt8(truncatingIfNeeded: x >> UInt32(8 * k)) }
    var input: [UInt32] = []
    var seed: UInt32 = 12345
    func next() -> UInt32 {
      seed = seed &* 1_664_525 &+ 1_013_904_223
      return seed
    }
    for i in 0..<128 {
      // Every byte value of the extremes comes up: 0, 0x7F, 0x80, 0xFF and the others.
      var w = next()
      if i % 8 == 0 { w = 0xFFFF_FFFF } else if i % 8 == 1 { w = 0x8080_8080 } else if i % 8 == 2 { w = 0x7F7F_7F7F }
      input.append(w)
    }
    // The accumulators sit by the ends of both ranges, so some sums saturate.
    let accs: [UInt32] = [0xFFFF_FF00, 0x7FFF_FF00, 0x8000_0010, 5, 0xFFFF_0000, 0x8000_0000, 0x7FFF_FFFF, 0]
    for i in 0..<64 { input.append(accs[i % accs.count] &+ (i % 3 == 0 ? 0 : UInt32(i))) }
    let out = [UInt32](repeating: 0, count: 64 * 5)
    var want: [UInt32] = []
    for i in 0..<64 {
      let a = input[i]
      let b = input[64 + i]
      let c = input[128 + i]
      var u: UInt64 = 0
      var s: Int64 = 0
      var su: Int64 = 0
      for k in 0..<4 {
        u += UInt64(byte(a, k)) * UInt64(byte(b, k))
        s += Int64(Int8(bitPattern: byte(a, k))) * Int64(Int8(bitPattern: byte(b, k)))
        su += Int64(Int8(bitPattern: byte(a, k))) * Int64(byte(b, k))
      }
      let uAcc = UInt32(min(u + UInt64(c), UInt64(UInt32.max)))
      let sAcc = UInt32(bitPattern: Int32(max(min(s + Int64(Int32(bitPattern: c)), Int64(Int32.max)), Int64(Int32.min))))
      want += [UInt32(u), UInt32(bitPattern: Int32(s)), UInt32(bitPattern: Int32(su)), uAcc, sAcc]
    }
    for (name, ir) in try variants(Self.dot) {
      let mc = Machine(ir)
      mc.setBuffer(0, 0, bytes(input + out))
      try mc.dispatch(groups: (1, 1, 1))
      let got = words(mc.storage[0]!)
      #expect(Array(got[192...]) == want, "\(name)")
    }
  }

  // MARK: Zero-initialized workgroup memory

  /// A Workgroup array of 100 words (more than the 64 invocations, so one round doesn't clear it) with an OpConstantNull
  /// initializer. Each invocation reads another's word before anything is written (out[i]), then writes i + 1 to its own, waits,
  /// and reads the next invocation's (out[64 + i]).
  static let zeroed = """
    OpCapability Shader
    OpMemoryModel Logical GLSL450
    OpEntryPoint GLCompute %main "main" %gid %lid
    OpExecutionMode %main LocalSize 64 1 1
    OpDecorate %gid BuiltIn GlobalInvocationId
    OpDecorate %lid BuiltIn LocalInvocationIndex
    OpDecorate %uarr ArrayStride 4
    OpMemberDecorate %B 0 Offset 0
    OpDecorate %B Block
    OpDecorate %buf DescriptorSet 0
    OpDecorate %buf Binding 0
    \(Corpus.prelude)
    %u100 = OpConstant %uint 100
    %u63 = OpConstant %uint 63
    %u7 = OpConstant %uint 7
    %u8 = OpConstant %uint 8
    %u264 = OpConstant %uint 264
    %gid = OpVariable %ptr_in_v3uint Input
    %lid = OpVariable %ptr_in_uint Input
    %uarr = OpTypeRuntimeArray %uint
    %B = OpTypeStruct %uarr
    %ptr_sb_B = OpTypePointer StorageBuffer %B
    %buf = OpVariable %ptr_sb_B StorageBuffer
    %arr = OpTypeArray %uint %u100
    %ptr_wg_arr = OpTypePointer Workgroup %arr
    %null = OpConstantNull %arr
    %shared = OpVariable %ptr_wg_arr Workgroup %null
    %main = OpFunction %void None %fn
    %entry = OpLabel
    %px = OpAccessChain %ptr_in_uint %gid %u0
    %i = OpLoad %uint %px
    %l = OpLoad %uint %lid
    %l7 = OpIAdd %uint %l %u7
    %other = OpBitwiseAnd %uint %l7 %u63
    %po = OpAccessChain %ptr_wg_uint %shared %other
    %first = OpLoad %uint %po
    %q0 = OpAccessChain %ptr_sb_uint %buf %u0 %i
    OpStore %q0 %first
    OpControlBarrier %u2 %u2 %u264
    %mine = OpAccessChain %ptr_wg_uint %shared %l
    %v = OpIAdd %uint %l %u1
    OpStore %mine %v
    OpControlBarrier %u2 %u2 %u264
    %l1 = OpIAdd %uint %l %u1
    %next = OpBitwiseAnd %uint %l1 %u63
    %pn = OpAccessChain %ptr_wg_uint %shared %next
    %second = OpLoad %uint %pn
    %oi = OpIAdd %uint %i %u64
    %q1 = OpAccessChain %ptr_sb_uint %buf %u0 %oi
    OpStore %q1 %second
    OpReturn
    OpFunctionEnd
    """

  @Test func aWorkgroupVariablesNullInitializerIsClearedBeforeTheShaderRuns() throws {
    let ir = try lowered(Self.zeroed)
    // The clear is 100 words over 64 invocations: two rounds of stores, the second clamped to the last word, then a barrier.
    var stores = 0
    var barriers = 0
    for line in ir.text.split(whereSeparator: { $0.isNewline }) {
      if line.firstRange(of: "store ") != nil && line.firstRange(of: "workgroup") == nil && line.firstRange(of: "ptradd") == nil { stores += 1 }
      if line.firstRange(of: "barrier") != nil { barriers += 1 }
    }
    #expect(barriers == 3, "the clear's, and the shader's two")
    #expect(stores >= 4, "two stores to the workgroup variable, and the shader's two to the buffer")
    for (name, ir) in try variants(Self.zeroed) {
      let mc = Machine(ir)
      mc.setBuffer(0, 0, [UInt8](repeating: 0xAB, count: 128 * 4))
      try mc.dispatch(groups: (1, 1, 1))
      let got = words(mc.storage[0]!)
      #expect(Array(got[0..<64]) == [UInt32](repeating: 0, count: 64), "\(name)")
      #expect(Array(got[64..<128]) == (0..<64).map { UInt32(($0 + 1) & 63) + 1 }, "\(name)")
    }
  }

  @Test func aWorkgroupVariablesInitializerThatIsNotNullIsRefused() throws {
    let nonNull = Self.zeroed.replacingOccurrences(of: "%arr = OpTypeArray %uint %u100", with: "%arr = OpTypeArray %uint %u2")
      .replacingOccurrences(of: "%null = OpConstantNull %arr", with: "%null = OpConstantComposite %arr %u1 %u2")
    #expect(throws: (any Error).self) { _ = try lowered(nonNull) }
  }

  // MARK: The Vulkan memory model

  static let memoryModel = """
    OpCapability Shader
    OpCapability VulkanMemoryModel
    OpCapability VulkanMemoryModelDeviceScope
    OpExtension "SPV_KHR_vulkan_memory_model"
    OpMemoryModel Logical Vulkan
    OpEntryPoint GLCompute %main "main" %gid
    OpExecutionMode %main LocalSize 64 1 1
    OpDecorate %gid BuiltIn GlobalInvocationId
    OpDecorate %uarr ArrayStride 4
    OpMemberDecorate %B 0 Offset 0
    OpDecorate %B Block
    OpDecorate %buf DescriptorSet 0
    OpDecorate %buf Binding 0
    \(Corpus.prelude)
    %gid = OpVariable %ptr_in_v3uint Input
    %uarr = OpTypeRuntimeArray %uint
    %B = OpTypeStruct %uarr
    %ptr_sb_B = OpTypePointer StorageBuffer %B
    %buf = OpVariable %ptr_sb_B StorageBuffer
    %main = OpFunction %void None %fn
    %entry = OpLabel
    %px = OpAccessChain %ptr_in_uint %gid %u0
    %i = OpLoad %uint %px
    %pa = OpAccessChain %ptr_sb_uint %buf %u0 %i
    %a = OpLoad %uint %pa 0x30 %u1
    %v = OpIAdd %uint %a %u1
    OpStore %pa %v 0x28 %u1
    OpReturn
    OpFunctionEnd
    """

  @Test func theVulkanMemoryModelsAccessOperandsAreFencesAroundTheAccess() throws {
    // 0x30 is NonPrivatePointer | MakePointerVisible and 0x28 NonPrivatePointer | MakePointerAvailable, each with a Device scope.
    let text = Self.memoryModel
    for (name, ir) in try variants(text) {
      var fences = 0
      for line in ir.text.split(whereSeparator: { $0.isNewline }) where line.firstRange(of: "membar") != nil { fences += 1 }
      #expect(fences == 2, "\(name): an acquire before the load and a release after the store")
      let mc = Machine(ir)
      mc.setBuffer(0, 0, bytes((0..<64).map { UInt32($0) * 3 }))
      try mc.dispatch(groups: (1, 1, 1))
      #expect(words(mc.storage[0]!) == (0..<64).map { UInt32($0) * 3 + 1 }, "\(name)")
    }
  }
}
