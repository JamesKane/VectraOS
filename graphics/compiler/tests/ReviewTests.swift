// SPDX-License-Identifier: BSD-3-Clause

// The review's checks of the front half (docs/review.md, graphics batch 2). Each states what valid SPIR-V or a pass
// should do; a failure here is a finding.

import ShaderCompiler
import ShaderTestKit
import Testing

/// `main` with a storage buffer of uints at (0, 0) and gl_GlobalInvocationID, four invocations.
private func compute(capabilities: String = "", types: String = "", body: String) -> String {
  """
  OpCapability Shader
  \(capabilities)
  OpMemoryModel Logical GLSL450
  OpEntryPoint GLCompute %main "main" %gid
  OpExecutionMode %main LocalSize 4 1 1
  OpDecorate %gid BuiltIn GlobalInvocationId
  OpDecorate %uarr ArrayStride 4
  OpMemberDecorate %B 0 Offset 0
  OpDecorate %B Block
  OpDecorate %buf DescriptorSet 0
  OpDecorate %buf Binding 0
  \(Corpus.prelude)
  \(types)
  %gid = OpVariable %ptr_in_v3uint Input
  %uarr = OpTypeRuntimeArray %uint
  %B = OpTypeStruct %uarr
  %ptr_sb_B = OpTypePointer StorageBuffer %B
  %buf = OpVariable %ptr_sb_B StorageBuffer
  %main = OpFunction %void None %fn
  %entry = OpLabel
  %px = OpAccessChain %ptr_in_uint %gid %u0
  %i = OpLoad %uint %px
  %out = OpAccessChain %ptr_sb_uint %buf %u0 %i
  \(body)
  OpReturn
  OpFunctionEnd
  """
}

private func run(_ ir: IRModule) throws -> [UInt32] {
  let mc = Machine(ir)
  mc.setBuffer(0, 0, [UInt8](repeating: 0, count: 16))
  try mc.dispatch(groups: (1, 1, 1))
  return words(mc.storage[0]!)
}

@Suite struct ReviewTests {
  // bvec4 m = bvec4(true, true, true, true); data[i] = uint(m.x) | uint(m.y) << 1 | ...
  // glslang stores the vector whole and loads a component through OpAccessChain.
  @Test func aBoolVectorStoredWholeIsReadByComponent() throws {
    var loads = ""
    for k in 0..<4 {
      loads += """
          %p\(k) = OpAccessChain %ptr_fn_bool %m %u\(k)
          %c\(k) = OpLoad %bool %p\(k)
          %s\(k) = OpSelect %uint %c\(k) %u\(k == 0 ? 1 : k == 1 ? 2 : k == 2 ? 4 : 10) %u0

        """
    }
    let text = compute(
      types: """
        %v4bool = OpTypeVector %bool 4
        %ptr_fn_v4bool = OpTypePointer Function %v4bool
        %ptr_fn_bool = OpTypePointer Function %bool
        %true = OpConstantTrue %bool
        %all = OpConstantComposite %v4bool %true %true %true %true
        """,
      body: """
        %m = OpVariable %ptr_fn_v4bool Function
        OpStore %m %all
        \(loads)
        %a = OpIAdd %uint %s0 %s1
        %b = OpIAdd %uint %s2 %s3
        %r = OpIAdd %uint %a %b
        OpStore %out %r
        """)
    for (name, ir) in try variants(text) {
      #expect(try run(ir) == [17, 17, 17, 17], "\(name)")
    }
  }

  @Test func helperInvocationIsReadAgainAfterADemote() throws {
    var f = build { f, b in
      let a = f.append(Inst(.builtin, .bool, [], imm: IRBuiltin.helperInvocation, imm2: -1), to: b)
      f.append(Inst(.demote, .void, []), to: b)
      let c = f.append(Inst(.builtin, .bool, [], imm: IRBuiltin.helperInvocation, imm2: -1), to: b)
      let x = f.append(Inst(.xor, .bool, [a, c]), to: b)
      let v = f.append(Inst(.select, .i32, [x, f.constant(.i32, 1), f.constant(.i32, 0)]), to: b)
      keep(&f, b, v)
    }
    f.eliminateCommonSubexpressions()
    #expect(opCount(f, .builtin) == 2, "\(f.text())")
  }

  @Test func twoVolatileLoadsStayTwo() throws {
    var f = build { f, b in
      let p = f.resource(set: 0, binding: 1, space: .storage)
      let a = f.append(Inst(.load, .i32, [p], imm: 4, imm2: 1), to: b)
      let c = f.append(Inst(.load, .i32, [p], imm: 4, imm2: 1), to: b)
      keep(&f, b, f.append(Inst(.isub, .i32, [a, c]), to: b))
    }
    f.eliminateCommonSubexpressions()
    #expect(opCount(f, .load) == 2, "\(f.text())")
  }

  // A loop whose header holds the work (one block: header, body and continue).
  private func loop(capabilities: String, types: String, work: String) -> String {
    compute(
      capabilities: capabilities, types: types,
      body: """
        OpBranch %loop
        %loop = OpLabel
        %n = OpPhi %uint %u0 %entry %next %loop
        \(work)
        %next = OpIAdd %uint %n %u1
        %more = OpULessThan %bool %next %u4
        OpLoopMerge %exit %loop None
        OpBranchConditional %more %loop %exit
        %exit = OpLabel
        OpStore %out %next
        """)
  }

  @Test func aLongDivisionInALoopHeaderStillVerifies() throws {
    let text = loop(
      capabilities: "OpCapability Int64", types: "%ulong = OpTypeInt 64 0",
      work: """
        %wi = OpUConvert %ulong %i
        %wn = OpUConvert %ulong %u3
        %q = OpUDiv %ulong %wi %wn
        %low = OpUConvert %uint %q
        OpStore %out %low
        """)
    var m = try lowered(text)
    try m.optimize()
    try m.verify(scalar: true)
    m.expandIntegerDivision()
    try m.verify(scalar: true)
  }

  @Test func aFloatAtomicInALoopHeaderStillVerifies() throws {
    let text = loop(
      capabilities: "OpCapability AtomicFloat32AddEXT",
      types: """
        %ptr_wg_float = OpTypePointer Workgroup %float
        %acc = OpVariable %ptr_wg_float Workgroup
        """,
      work: "%old = OpAtomicFAddEXT %float %acc %u1 %u0 %f1")
    var m = try lowered(text)
    try m.optimize()
    try m.verify(scalar: true)
    m.expandAtomics()
    try m.verify(scalar: true)
  }

  // switch (uint16_t(i) + 65535us) { case 0: 7; default: 9 }: invocation 1 takes case 0.
  @Test func aSwitchOnAWrappedSixteenBitSelector() throws {
    let text = compute(
      capabilities: "OpCapability Int16",
      types: """
        %ushort = OpTypeInt 16 0
        %max = OpConstant %ushort 65535
        %u7 = OpConstant %uint 7
        %u9 = OpConstant %uint 9
        """,
      body: """
        %s = OpUConvert %ushort %i
        %t = OpIAdd %ushort %s %max
        OpSelectionMerge %end None
        OpSwitch %t %other 0 %zero
        %zero = OpLabel
        OpStore %out %u7
        OpBranch %end
        %other = OpLabel
        OpStore %out %u9
        OpBranch %end
        %end = OpLabel
        """)
    var m = try lowered(text)
    try m.optimize()
    #expect(try run(m) == [9, 7, 9, 9])
    m.legalizeNarrowIntegers()
    try m.verify(scalar: true)
    #expect(try run(m) == [9, 7, 9, 9], "after legalizeNarrowIntegers")
  }

  // GL_EXT_shader_16bit_storage alone declares a 16-bit float under the storage capability, as for integers.
  @Test func aSixteenBitFloatDeclaredForStorageAloneIsAccepted() throws {
    let text = compute(
      capabilities: "OpCapability StorageBuffer16BitAccess", types: "%half = OpTypeFloat 16",
      body: "OpStore %out %i")
    #expect(throws: Never.self) { try lowered(text) }
  }

  // packUint2x32 and unpackUint2x32 (GL_EXT_shader_explicit_arithmetic_types_int64).
  @Test func aBitcastBetweenUlongAndUvec2Compiles() throws {
    let text = compute(
      capabilities: "OpCapability Int64",
      types: """
        %ulong = OpTypeInt 64 0
        %v2uint = OpTypeVector %uint 2
        """,
      body: """
        %v = OpCompositeConstruct %v2uint %i %u1
        %w = OpBitcast %ulong %v
        %b = OpBitcast %v2uint %w
        %x = OpCompositeExtract %uint %b 0
        OpStore %out %x
        """)
    #expect(throws: Never.self) { _ = try variants(text) }
  }

  // Core shader instructions of a Vulkan 1.3 device that no page's BUGS lists.
  @Test func findILsbAndPackUnormLower() throws {
    for (name, body) in [
      ("FindILsb", "%r = OpExtInst %uint %glsl 73 %i\nOpStore %out %r"),
      ("PackUnorm4x8", "%v = OpCompositeConstruct %v4float %f0 %f1 %f0 %f1\n%r = OpExtInst %uint %glsl 55 %v\nOpStore %out %r"),
    ] {
      let text = compute(types: "", body: body).replacingOccurrences(
        of: "OpMemoryModel", with: "%glsl = OpExtInstImport \"GLSL.std.450\"\nOpMemoryModel")
      #expect(throws: Never.self, "\(name)") { try lowered(text) }
    }
  }

  @Test func bitCountAndModuleProcessedAreAccepted() throws {
    // OpBitCount (205) in place of an OpNot (200).
    var w = try assemble(compute(body: "%r = OpNot %uint %i\nOpStore %out %r"))
    var k = 5
    while k < w.count {
      if w[k] & 0xffff == 200 { w[k] = w[k] & 0xffff_0000 | 205 }
      k += Int(w[k] >> 16)
    }
    #expect(SPIRVModule.unsupported(words: w) == [])
    // OpModuleProcessed (330) "ab": a debug instruction any module may carry.
    var d = try assemble(compute(body: "OpStore %out %i"))
    d.insert(contentsOf: [2 << 16 | 330, 0x0000_6261], at: 5)
    #expect(SPIRVModule.unsupported(words: d) == [])
  }
}
