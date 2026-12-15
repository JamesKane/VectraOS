// SPDX-License-Identifier: BSD-3-Clause

// Component review checks of the Valhall backend (docs/review.md): each states what valid SPIR-V means and fails while the
// backend does something else.

import MaliCore
import ShaderCompiler
import ShaderTestKit
import Testing
import ValhallBackend
import ValhallBridge
import ValhallInterp
import ValhallISA

private func words(_ b: [UInt8]) -> [UInt32] {
  stride(from: 0, to: b.count, by: 4).map { at in (0..<4).reduce(UInt32(0)) { $0 | UInt32(b[at + $1]) << UInt32(8 * $1) } }
}

/// A compute shader of one invocation over a storage buffer `data` (set 0, binding 0).
private func oneInvocation(_ declarations: String, _ body: String) -> String {
  """
  OpCapability Shader
  OpMemoryModel Logical GLSL450
  OpEntryPoint GLCompute %main "main"
  OpExecutionMode %main LocalSize 1 1 1
  OpDecorate %uarr ArrayStride 4
  OpMemberDecorate %B 0 Offset 0
  OpDecorate %B Block
  OpDecorate %buf DescriptorSet 0
  OpDecorate %buf Binding 0
  \(Corpus.prelude)
  %uarr = OpTypeRuntimeArray %uint
  %B = OpTypeStruct %uarr
  %ptr_sb_B = OpTypePointer StorageBuffer %B
  %buf = OpVariable %ptr_sb_B StorageBuffer
  \(declarations)
  %main = OpFunction %void None %fn
  %entry = OpLabel
  \(body)
  OpReturn
  OpFunctionEnd
  """
}

private func runWords(_ text: String, _ input: [UInt32]) throws -> [UInt32] {
  let cs = try ValhallBackend.compile(try lowered(text))
  let out = try HostRun.dispatch(cs, buffers: [Buffer(set: 0, binding: 0, bytes: bytes(input))], grid: (1, 1, 1))
  return words(out[0].bytes)
}

@Suite struct ValhallReviewTests {
  /// A bvec4 stored whole and read by component takes a word a lane, as an access chain indexes it.
  @Test func aBoolVectorStoredWholeIsReadByComponent() throws {
    var loads = ""
    for k in 0..<4 {
      loads += """
          %p\(k) = OpAccessChain %ptr_fn_bool %m %u\(k)
          %c\(k) = OpLoad %bool %p\(k)
          %s\(k) = OpSelect %uint %c\(k) %u\(k == 0 ? 1 : k == 1 ? 2 : k == 2 ? 4 : 10) %u0

        """
    }
    let text = oneInvocation(
      """
      %v4bool = OpTypeVector %bool 4
      %ptr_fn_v4bool = OpTypePointer Function %v4bool
      %ptr_fn_bool = OpTypePointer Function %bool
      %true = OpConstantTrue %bool
      %all = OpConstantComposite %v4bool %true %true %true %true
      """,
      """
      %m = OpVariable %ptr_fn_v4bool Function
      OpStore %m %all
      \(loads)
      %a = OpIAdd %uint %s0 %s1
      %b = OpIAdd %uint %s2 %s3
      %r = OpIAdd %uint %a %b
      %out = OpAccessChain %ptr_sb_uint %buf %u0 %u0
      OpStore %out %r
      """)
    #expect(try runWords(text, [0]) == [17])
  }

  /// A vector of two words and a 64-bit integer, the low word first.
  @Test func aBitcastsLanesAreLowFirst() throws {
    let text = oneInvocation(
      """
      %ulong = OpTypeInt 64 0
      %v2uint = OpTypeVector %uint 2
      %two = OpConstant %ulong 8589934592L
      """,
      """
      %p0 = OpAccessChain %ptr_sb_uint %buf %u0 %u0
      %i = OpLoad %uint %p0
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
      %p1 = OpAccessChain %ptr_sb_uint %buf %u0 %u1
      OpStore %p1 %hi
      %p2 = OpAccessChain %ptr_sb_uint %buf %u0 %u2
      OpStore %p2 %lo
      %p3 = OpAccessChain %ptr_sb_uint %buf %u0 %u3
      OpStore %p3 %c0
      OpStore %p0 %c1
      """
    ).replacingOccurrences(of: "OpCapability Shader", with: "OpCapability Shader\nOpCapability Int64")
    #expect(try runWords(text, [7, 0, 0, 0]) == [2, 1, 7, 7])
  }

  /// Case values that differ only above bit 31.
  @Test func aSwitchOnASixtyFourBitSelectorComparesBothWords() throws {
    let text = oneInvocation(
      """
      %ulong = OpTypeInt 64 0
      %u7 = OpConstant %uint 7
      %u9 = OpConstant %uint 9
      %high = OpConstant %ulong 4294967296L
      """,
      """
      %p0 = OpAccessChain %ptr_sb_uint %buf %u0 %u0
      %x = OpLoad %uint %p0
      %w = OpUConvert %ulong %x
      %s = OpIAdd %ulong %w %high
      OpSelectionMerge %end None
      OpSwitch %s %other 1L %low 4294967297L %both
      %low = OpLabel
      OpStore %p0 %u7
      OpBranch %end
      %both = OpLabel
      OpStore %p0 %u9
      OpBranch %end
      %other = OpLabel
      OpStore %p0 %u4
      OpBranch %end
      %end = OpLabel
      """
    ).replacingOccurrences(of: "OpCapability Shader", with: "OpCapability Shader\nOpCapability Int64")
    #expect(try runWords(text, [1]) == [9])
    #expect(try runWords(text, [2]) == [4])
  }

  /// The bit, extended-arithmetic and pack instructions as compiled.
  @Test func theBitInstructionsOnTheHardwaresModel() throws {
    let cs = try ValhallBackend.compile(try lowered(BitCorpus.text))
    for (x, y) in BitCorpus.inputs {
      let input = [x, y] + [UInt32](repeating: 0, count: BitCorpus.names.count)
      let got = words(try HostRun.dispatch(cs, buffers: [Buffer(set: 0, binding: 0, bytes: bytes(input))], grid: (1, 1, 1))[0].bytes)
      for (k, e) in BitCorpus.expected(x, y).enumerated() {
        // The hardware divides by a reciprocal: an unpack's quotient may be an ulp off (Vulkan allows a division 2.5).
        let slack: UInt32 = BitCorpus.names[k].utf8.starts(with: "Unpack".utf8) ? 1 : 0
        if let e {
          #expect(got[k + 2] &- e &+ slack <= 2 * slack, "\(BitCorpus.names[k])(\(x), \(y)): \(got[k + 2]) != \(e)")
        }
      }
    }
  }

  /// A boolean that is the constant true in one arm: `!` of it is false (it is copied into the phi as 1, not all ones).
  @Test func aBooleanThatIsSometimesAConstant() throws {
    let text = oneInvocation(
      "%true = OpConstantTrue %bool\n%false = OpConstantFalse %bool",
      """
      %p0 = OpAccessChain %ptr_sb_uint %buf %u0 %u0
      %x = OpLoad %uint %p0
      %c = OpUGreaterThan %bool %x %u4
      OpSelectionMerge %m None
      OpBranchConditional %c %t %e
      %t = OpLabel
      OpBranch %m
      %e = OpLabel
      OpBranch %m
      %m = OpLabel
      %b = OpPhi %bool %true %t %false %e
      %n = OpLogicalNot %bool %b
      %rn = OpSelect %uint %n %u1 %u2
      %eq = OpLogicalEqual %bool %b %c
      %re = OpSelect %uint %eq %u1 %u2
      %p1 = OpAccessChain %ptr_sb_uint %buf %u0 %u1
      OpStore %p1 %rn
      %p2 = OpAccessChain %ptr_sb_uint %buf %u0 %u2
      OpStore %p2 %re
      """)
    // x = 10: b is true, so !b is false (2) and b == c (1).
    let got = try runWords(text, [10, 0, 0])
    #expect(got == [10, 2, 1], "\(got)")
  }

  /// The loop-flag idiom: `if (!found)` after `found` was set to the constant true.
  @Test func aBranchOnTheNegationOfAConstantTrue() throws {
    let text = oneInvocation(
      "%true = OpConstantTrue %bool\n%false = OpConstantFalse %bool",
      """
      %p0 = OpAccessChain %ptr_sb_uint %buf %u0 %u0
      %x = OpLoad %uint %p0
      %c = OpUGreaterThan %bool %x %u4
      OpSelectionMerge %m None
      OpBranchConditional %c %t %e
      %t = OpLabel
      OpBranch %m
      %e = OpLabel
      OpBranch %m
      %m = OpLabel
      %found = OpPhi %bool %true %t %false %e
      %n = OpLogicalNot %bool %found
      %p1 = OpAccessChain %ptr_sb_uint %buf %u0 %u1
      OpSelectionMerge %done None
      OpBranchConditional %n %not %done
      %not = OpLabel
      OpStore %p1 %u30
      OpBranch %done
      %done = OpLabel
      """)
    let got = try runWords(text, [10, 0])
    #expect(got == [10, 0], "\(got)")
  }

  /// A shared two-dimensional array indexed by two access chains, each index run-time.
  @Test func twoRunTimeStepsOfAPointer() throws {
    let text = oneInvocation(
      """
      %row = OpTypeArray %uint %u4
      %grid = OpTypeArray %row %u4
      %ptr_wg_grid = OpTypePointer Workgroup %grid
      %ptr_wg_row = OpTypePointer Workgroup %row
      %w = OpVariable %ptr_wg_grid Workgroup
      """,
      """
      %p0 = OpAccessChain %ptr_sb_uint %buf %u0 %u0
      %y = OpLoad %uint %p0
      %p1 = OpAccessChain %ptr_sb_uint %buf %u0 %u1
      %x = OpLoad %uint %p1
      %r = OpAccessChain %ptr_wg_row %w %y
      %a = OpAccessChain %ptr_wg_uint %r %x
      OpStore %a %u30
      %a0 = OpAccessChain %ptr_wg_uint %w %u2 %u3
      %v = OpLoad %uint %a0
      %p2 = OpAccessChain %ptr_sb_uint %buf %u0 %u2
      OpStore %p2 %v
      """)
    let got = try runWords(text, [2, 3, 0])
    #expect(got == [2, 3, 30], "\(got)")
  }

  /// A buffer_reference pointer walked in a loop (bufferDeviceAddress, which the Mali device reports).
  @Test func aPointerThatIsALoopVariable() throws {
    let text = """
      OpCapability Shader
      OpCapability PhysicalStorageBufferAddresses
      OpMemoryModel PhysicalStorageBuffer64 GLSL450
      OpEntryPoint GLCompute %main "main"
      OpExecutionMode %main LocalSize 1 1 1
      OpDecorate %ptr_psb_uint ArrayStride 4
      OpMemberDecorate %Root 0 Offset 0
      OpDecorate %Root Block
      \(Corpus.prelude)
      %ptr_psb_uint = OpTypePointer PhysicalStorageBuffer %uint
      %Root = OpTypeStruct %ptr_psb_uint
      %ptr_pc_Root = OpTypePointer PushConstant %Root
      %root = OpVariable %ptr_pc_Root PushConstant
      %ptr_pc_psb = OpTypePointer PushConstant %ptr_psb_uint
      %main = OpFunction %void None %fn
      %entry = OpLabel
      %pp = OpAccessChain %ptr_pc_psb %root %u0
      %p0 = OpLoad %ptr_psb_uint %pp
      OpBranch %head
      %head = OpLabel
      %p = OpPhi %ptr_psb_uint %p0 %entry %pn %cont
      %i = OpPhi %uint %u0 %entry %in %cont
      %s = OpPhi %uint %u0 %entry %sn %cont
      %c = OpULessThan %bool %i %u4
      OpLoopMerge %merge %cont None
      OpBranchConditional %c %body %merge
      %body = OpLabel
      %v = OpLoad %uint %p Aligned 4
      %sn = OpIAdd %uint %s %v
      OpBranch %cont
      %cont = OpLabel
      %pn = OpPtrAccessChain %ptr_psb_uint %p %u1
      %in = OpIAdd %uint %i %u1
      OpBranch %head
      %merge = OpLabel
      %q = OpPtrAccessChain %ptr_psb_uint %p0 %u10
      OpStore %q %s Aligned 4
      OpReturn
      OpFunctionEnd
      """
    let cs = try ValhallBackend.compile(try lowered(text))
    // The bridge maps the first buffer at 0x1000_0000.
    let input: [UInt32] = [1, 2, 3, 4, 0, 0, 0, 0, 0, 0, 0]
    let out = try HostRun.dispatch(cs, buffers: [Buffer(set: 0, binding: 0, bytes: bytes(input))], push: [0x1000_0000, 0], grid: (1, 1, 1))
    let got = words(out[0].bytes)
    #expect(got[10] == 10, "\(got)")
  }

  /// An invocation reads back its own image store (program order within an invocation).
  @Test func anImageReadAfterAStoreOfTheSameTexel() throws {
    let text = """
      OpCapability Shader
      OpCapability StorageImageExtendedFormats
      OpMemoryModel Logical GLSL450
      OpEntryPoint GLCompute %main "main"
      OpExecutionMode %main LocalSize 1 1 1
      OpDecorate %img DescriptorSet 0
      OpDecorate %img Binding 0
      \(Corpus.prelude)
      %int0 = OpConstant %int 0
      %int1 = OpConstant %int 1
      %v2int = OpTypeVector %int 2
      %v4uint = OpTypeVector %uint 4
      %c0 = OpConstantComposite %v2int %int0 %int0
      %c1 = OpConstantComposite %v2int %int1 %int0
      %Img = OpTypeImage %uint 1 0 0 0 2 33
      %ptr_img = OpTypePointer UniformConstant %Img
      %img = OpVariable %ptr_img UniformConstant
      %main = OpFunction %void None %fn
      %entry = OpLabel
      %i = OpLoad %Img %img
      %a = OpImageRead %v4uint %i %c0
      %one = OpCompositeConstruct %v4uint %u1 %u0 %u0 %u0
      %n = OpIAdd %v4uint %a %one
      OpImageWrite %i %c0 %n
      %b = OpImageRead %v4uint %i %c0
      OpImageWrite %i %c1 %b
      OpReturn
      OpFunctionEnd
      """
    let cs = try ValhallBackend.compile(try lowered(text))
    let image = HostImage(binding: 0, .init(bytes: bytes([UInt32(41), 0]), width: 2, format: .r32Uint))
    let out = try HostRun.dispatch(cs, buffers: [], images: [image], grid: (1, 1, 1))
    let got = words(out.images[0].elements[0].bytes)
    #expect(got == [42, 42], "\(got)")
  }

  /// A pointer read from one buffer_reference block is stored in another.
  @Test func aPointerThatIsStored() throws {
    let text = """
      OpCapability Shader
      OpCapability PhysicalStorageBufferAddresses
      OpMemoryModel PhysicalStorageBuffer64 GLSL450
      OpEntryPoint GLCompute %main "main"
      OpExecutionMode %main LocalSize 1 1 1
      OpMemberDecorate %Node 0 Offset 0
      OpDecorate %Node Block
      OpMemberDecorate %Root 0 Offset 0
      OpDecorate %Root Block
      OpTypeForwardPointer %ptr_psb_Node PhysicalStorageBuffer
      \(Corpus.prelude)
      %Node = OpTypeStruct %ptr_psb_Node
      %ptr_psb_Node = OpTypePointer PhysicalStorageBuffer %Node
      %Root = OpTypeStruct %ptr_psb_Node
      %ptr_pc_Root = OpTypePointer PushConstant %Root
      %root = OpVariable %ptr_pc_Root PushConstant
      %ptr_pc_psb = OpTypePointer PushConstant %ptr_psb_Node
      %ptr_psb_psb = OpTypePointer PhysicalStorageBuffer %ptr_psb_Node
      %main = OpFunction %void None %fn
      %entry = OpLabel
      %pp = OpAccessChain %ptr_pc_psb %root %u0
      %node = OpLoad %ptr_psb_Node %pp
      %np = OpAccessChain %ptr_psb_psb %node %u0
      %next = OpLoad %ptr_psb_Node %np Aligned 8
      %np2 = OpAccessChain %ptr_psb_psb %next %u0
      OpStore %np2 %next Aligned 8
      OpReturn
      OpFunctionEnd
      """
    _ = try ValhallBackend.compile(try lowered(text))
  }

  /// Many values live together: more than the registers, each one spilled once.
  @Test(arguments: [100, 300, 450, 600]) func manyValuesLiveAtOnce(_ n: Int) throws {
    var declarations = ""
    var body = ""
    for k in 0..<n {
      declarations += "%k\(k) = OpConstant %uint \(k + 100)\n"
      body += "%p\(k) = OpAccessChain %ptr_sb_uint %buf %u0 %k\(k)\n%v\(k) = OpLoad %uint %p\(k)\n"
    }
    var sum = "%v0"
    for k in 1..<n {
      body += "%s\(k) = OpIAdd %uint \(sum) %v\(n - k)\n"
      sum = "%s\(k)"
    }
    body += "%q = OpAccessChain %ptr_sb_uint %buf %u0 %u0\nOpStore %q \(sum)"
    _ = try ValhallBackend.compile(try lowered(oneInvocation(declarations, body)))
  }

  /// OpIsHelperInvocationEXT after a demote is not the one before it. (The merge is the IR passes', outside valhall.)
  @Test func aHelperQueryAfterADemote() throws {
    let text = """
      OpCapability Shader
      OpCapability DemoteToHelperInvocation
      OpMemoryModel Logical GLSL450
      OpEntryPoint Fragment %main "main" %col
      OpExecutionMode %main OriginUpperLeft
      OpDecorate %col Location 0
      \(Corpus.graphicsPrelude)
      %col = OpVariable %ptr_out_v4 Output
      %c0 = OpConstantComposite %v4float %f1 %f0 %f0 %f1
      %c1 = OpConstantComposite %v4float %f0 %f1 %f0 %f1
      %main = OpFunction %void None %fn
      %entry = OpLabel
      %a = OpUndef %bool
      OpDemoteToHelperInvocation
      %b = OpUndef %bool
      %x = OpSelect %float %a %f1 %f0
      %y = OpSelect %float %b %f1 %f0
      %v = OpCompositeConstruct %v4float %x %y %f0 %f1
      OpStore %col %v
      OpReturn
      OpFunctionEnd
      """
    var words = try assemble(text)
    var at = 5
    while at < words.count {
      // OpUndef (1) to OpIsHelperInvocationEXT (5381): a result type and a result.
      if words[at] == 3 << 16 | 1 { words[at] = 3 << 16 | 5381 }
      at += Int(words[at] >> 16)
    }
    var ir = try IRModule.lower(try SPIRVModule.parse(words: words))
    try ir.optimize()
    let f = ir.functions[ir.entry]
    var queries = 0
    for b in f.blocks { for id in b.insts where f.insts[id].op == .builtin { queries += 1 } }
    #expect(queries == 2, "\(queries)")
  }
}

/// A loop whose header holds the work, so that a split the backend makes there (an inlined call, a float atomic's
/// compare-exchange loop) has to leave the loop's annotation on a header: the loop must still run its four rounds.
@Suite struct ValhallLoopHeaderSplitTests {
  private static func loop(_ declarations: String, work: String) -> String {
    oneInvocation(
      declarations,
      """
      %p0 = OpAccessChain %ptr_sb_uint %buf %u0 %u0
      OpBranch %loop
      %loop = OpLabel
      %n = OpPhi %uint %u0 %entry %next %loop
      \(work)
      %next = OpIAdd %uint %n %u1
      %more = OpULessThan %bool %next %u4
      OpLoopMerge %exit %loop None
      OpBranchConditional %more %loop %exit
      %exit = OpLabel
      OpStore %p0 %next
      """)
  }

  @Test func anInlinedCallInALoopHeaderKeepsTheLoop() throws {
    let text = Self.loop(
      """
      %fn_bump = OpTypeFunction %uint %uint
      %bump = OpFunction %uint None %fn_bump
      %v = OpFunctionParameter %uint
      %bentry = OpLabel
      %w = OpIAdd %uint %v %u3
      OpReturnValue %w
      OpFunctionEnd
      """,
      work: """
        %c = OpFunctionCall %uint %bump %n
        %q = OpAccessChain %ptr_sb_uint %buf %u0 %u1
        OpStore %q %c
        """)
    #expect(try runWords(text, [0, 0]) == [4, 6])
  }

  @Test func aFloatAtomicInALoopHeaderKeepsTheLoop() throws {
    let text = Self.loop(
      """
      %ptr_wg_float = OpTypePointer Workgroup %float
      %acc = OpVariable %ptr_wg_float Workgroup
      """,
      work: "%old = OpAtomicFAddEXT %float %acc %u1 %u0 %f1")
      .replacingOccurrences(of: "OpCapability Shader", with: "OpCapability Shader\nOpCapability AtomicFloat32AddEXT\nOpExtension \"SPV_EXT_shader_atomic_float_add\"")
    #expect(try runWords(text, [0, 0])[0] == 4)
  }
}
