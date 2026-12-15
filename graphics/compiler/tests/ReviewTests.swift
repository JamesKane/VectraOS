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
    let before = try run(m)
    m.expandIntegerDivision()
    try m.verify(scalar: true)
    #expect(try run(m) == before)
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
    let before = try run(m)
    m.expandAtomics()
    try m.verify(scalar: true)
    #expect(try run(m) == before)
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

  // Lane 0 is the low word, both ways.
  @Test func aBitcastsLanesAreLowFirst() throws {
    let text = compute(
      capabilities: "OpCapability Int64",
      types: """
        %ulong = OpTypeInt 64 0
        %v2uint = OpTypeVector %uint 2
        %two = OpConstant %ulong 8589934592L
        %u100 = OpConstant %uint 100
        %u1000 = OpConstant %uint 1000
        """,
      body: """
        %v = OpCompositeConstruct %v2uint %i %u1
        %w = OpBitcast %ulong %v
        %sh = OpShiftRightLogical %ulong %w %u32
        %hi = OpUConvert %uint %sh
        %lo = OpUConvert %uint %w
        %wi = OpUConvert %ulong %i
        %x = OpIAdd %ulong %wi %two
        %b = OpBitcast %v2uint %x
        %c0 = OpCompositeExtract %uint %b 0
        %c1 = OpCompositeExtract %uint %b 1
        %t0 = OpIMul %uint %hi %u1000
        %t1 = OpIMul %uint %lo %u100
        %t2 = OpIMul %uint %c1 %u10
        %s0 = OpIAdd %uint %t0 %t1
        %s1 = OpIAdd %uint %t2 %c0
        %r = OpIAdd %uint %s0 %s1
        OpStore %out %r
        """)
    for (name, ir) in try variants(text) { #expect(try run(ir) == [1020, 1121, 1222, 1323], "\(name)") }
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

// The expansions of LowerBits.swift, run on the IR at the edge inputs.
@Suite struct BitInstructionTests {
  @Test func everyInstructionGivesItsResultAtTheEdges() throws {
    for (name, ir) in try variants(BitCorpus.text) {
      for (x, y) in BitCorpus.inputs {
        let mc = Machine(ir)
        mc.setBuffer(0, 0, bytes([x, y] + [UInt32](repeating: 0, count: BitCorpus.names.count)))
        try mc.dispatch(groups: (1, 1, 1))
        let got = words(mc.storage[0]!)
        for (k, e) in BitCorpus.expected(x, y).enumerated() {
          if let e { #expect(got[k + 2] == e, "\(name) \(BitCorpus.names[k])(\(x), \(y)): \(got[k + 2]) != \(e)") }
        }
      }
    }
  }

  @Test func copyMemoryNonSemanticAndTheWholeValueLimit() throws {
    // OpCopyMemory of a whole array, and debug instructions at module scope and in a function.
    let text = compute(
      types: """
        %arr = OpTypeArray %uint %u2
        %ptr_fn_arr = OpTypePointer Function %arr
        %ptr_fn_u = OpTypePointer Function %uint
        %seven = OpConstant %uint 7
        %init = OpConstantComposite %arr %seven %seven
        %d0 = OpExtInst %void %dbg 1 %u0
        """,
      body: """
        %a = OpVariable %ptr_fn_arr Function %init
        %b = OpVariable %ptr_fn_arr Function
        OpCopyMemory %b %a
        %d1 = OpExtInst %void %dbg 2 %u0
        %p = OpAccessChain %ptr_fn_u %b %u1
        %v = OpLoad %uint %p
        OpStore %out %v
        """
    ).replacingOccurrences(of: "OpMemoryModel", with: "%dbg = OpExtInstImport \"NonSemantic.Shader.DebugInfo.100\"\nOpMemoryModel")
    for (name, ir) in try variants(text) { #expect(try run(ir) == [7, 7, 7, 7], "\(name)") }
    #expect(SPIRVModule.unsupported(words: try assemble(text)) == [])
    // Arrays of arrays multiply past the limit, in a null constant.
    let big = compute(
      types: """
        %u100 = OpConstant %uint 100
        %inner = OpTypeArray %uint %u100
        %outer = OpTypeArray %inner %u100
        %nothing = OpConstantNull %outer
        """,
      body: "%e = OpCompositeExtract %uint %nothing 0 0\nOpStore %out %e")
    #expect(throws: CompileError.self) { try lowered(big) }
  }

  // GLSL `precise`: a product and a sum stay two operations, and the dot product's fused steps are split.
  @Test func noContractionKeepsProductsAndSumsApart() throws {
    let body = """
      %v = OpConvertUToF %float %i
      %m = OpFMul %float %v %v
      %s = OpFAdd %float %m %v
      %vec = OpCompositeConstruct %v4float %v %v %v %v
      %d = OpDot %float %vec %vec
      %t = OpFAdd %float %s %d
      %r = OpConvertFToU %uint %t
      OpStore %out %r
      """
    let plain = compute(types: "", body: body)
    let precise = plain.replacingOccurrences(
      of: "OpDecorate %uarr ArrayStride 4",
      with: "OpDecorate %uarr ArrayStride 4\nOpDecorate %s NoContraction\nOpDecorate %d NoContraction")
    var a = try lowered(precise)
    #expect(opCount(a.functions[0], .fma) == 0)
    try a.optimize()
    for k in 0..<a.functions.count { _ = a.functions[k].contractMultiplyAdds() }
    // %t may contract with nothing: its operands are a sum and a sum.
    #expect(opCount(a.functions[0], .fma) == 0, "\(a.functions[0].text())")
    var b = try lowered(plain)
    try b.optimize()
    for k in 0..<b.functions.count { _ = b.functions[k].contractMultiplyAdds() }
    #expect(opCount(b.functions[0], .fma) > 0)
    #expect(try run(a) == [0, 6, 22, 48])
  }
}
