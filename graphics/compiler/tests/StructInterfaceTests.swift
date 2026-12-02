// SPDX-License-Identifier: BSD-3-Clause

// Stage interfaces of structures: an array of a structure of one vector, as GLSL's `out R outColor[3]` makes, takes a
// location an element, and the chain picks the element and then the member.

import ShaderCompiler
import ShaderTestKit
import Testing

@Suite struct StructInterfaceTests {
  /// layout(location = 0) in R inColor[3]; (struct R { vec4 rgba; }) with out = inColor[2].rgba + inColor[1].rgba.
  static let fragment = """
    OpCapability Shader
    OpMemoryModel Logical GLSL450
    OpEntryPoint Fragment %main "main" %col %in
    OpExecutionMode %main OriginUpperLeft
    OpDecorate %col Location 0
    OpDecorate %in Location 0
    \(Corpus.graphicsPrelude)
    %R = OpTypeStruct %v4float
    %u3 = OpConstant %int 3
    %i2 = OpConstant %int 2
    %arr = OpTypeArray %R %u3
    %ptr_in_arr = OpTypePointer Input %arr
    %col = OpVariable %ptr_out_v4 Output
    %in = OpVariable %ptr_in_arr Input
    %main = OpFunction %void None %fn
    %entry = OpLabel
    %p2 = OpAccessChain %ptr_in_v4 %in %i2 %i0
    %a = OpLoad %v4float %p2
    %p1 = OpAccessChain %ptr_in_v4 %in %i1 %i0
    %b = OpLoad %v4float %p1
    %s = OpFAdd %v4float %a %b
    OpStore %col %s
    OpReturn
    OpFunctionEnd
    """

  /// layout(location = 0) out R outColor[3]; each element's rgba written, and the position.
  static let vertex = """
    OpCapability Shader
    OpMemoryModel Logical GLSL450
    OpEntryPoint Vertex %main "main" %pos %out
    OpMemberDecorate %PerVertex 0 BuiltIn Position
    OpDecorate %PerVertex Block
    OpDecorate %out Location 0
    \(Corpus.graphicsPrelude)
    %PerVertex = OpTypeStruct %v4float
    %ptr_out_PerVertex = OpTypePointer Output %PerVertex
    %pos = OpVariable %ptr_out_PerVertex Output
    %R = OpTypeStruct %v4float
    %u3 = OpConstant %int 3
    %i2 = OpConstant %int 2
    %arr = OpTypeArray %R %u3
    %ptr_out_arr = OpTypePointer Output %arr
    %out = OpVariable %ptr_out_arr Output
    %main = OpFunction %void None %fn
    %entry = OpLabel
    %c = OpCompositeConstruct %v4float %f0 %f1 %f0 %f1
    %p0 = OpAccessChain %ptr_out_v4 %out %i0 %i0
    OpStore %p0 %c
    %p1 = OpAccessChain %ptr_out_v4 %out %i1 %i0
    OpStore %p1 %c
    %p2 = OpAccessChain %ptr_out_v4 %out %i2 %i0
    OpStore %p2 %c
    %gp = OpAccessChain %ptr_out_v4 %pos %i0
    OpStore %gp %c
    OpReturn
    OpFunctionEnd
    """

  @Test func anArrayOfStructsIsReadByElementAndMember() throws {
    let ir = try lowered(Self.fragment)
    // One input a location, three locations, as an array of three vectors.
    #expect(ir.inputs.map { $0.location }.sorted() == [0, 1, 2])
  }

  @Test func anArrayOfStructsIsWrittenByElementAndMember() throws {
    let ir = try lowered(Self.vertex)
    var locations: [Int] = []
    for o in ir.outputs where o.builtin < 0 { locations.append(o.location) }
    #expect(locations == [0, 1, 2])
  }
}
