// SPDX-License-Identifier: BSD-3-Clause

// UIGPU's shaders (ui/gpu/shaders, made by `vx shaders`) on the Valhall backend: the Mali driver compiles the
// SPIR-V it is given when a pipeline is made, so a construct the compiler refuses is a frame the GPU can't draw. The
// fragment shader once failed here with "an Output variable is used outside the entry function": the compiler takes
// the output's store in `main` only, so the shader's helpers return what `main` writes.

import ShaderCompiler
import ShaderTestKit
import Testing
import ValhallBackend

@Suite struct UIShaderTests {
  @Test func uiFragCompilesWithItsSixFlatInputs() throws {
    let words = try #require(treeWords("ui/gpu/shaders/ui.frag.spv"))
    #expect(SPIRVModule.unsupported(words: words) == [])
    let c = try ValhallBackend.compileGraphics(spirv: words)
    let f = try #require(c.fragment)
    #expect(f.inputLocations == [0, 1, 2, 3, 4, 5])
    #expect(f.discards)
    // Texels are fetched through the heap's textures, the index from a flat input (a uniform handle: a loop).
    #expect(c.instructions.contains { $0.mnemonic == "TEX_FETCH" })
    #expect(c.instructions.filter { $0.mnemonic == "BLEND" }.count == 1)
  }

  @Test func uiVertCompiles() throws {
    let words = try #require(treeWords("ui/gpu/shaders/ui.vert.spv"))
    #expect(SPIRVModule.unsupported(words: words) == [])
    _ = try ValhallBackend.compileGraphics(spirv: words)
  }
}
