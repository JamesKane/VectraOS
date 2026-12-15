// SPDX-License-Identifier: BSD-3-Clause

// `precise` (GLSL ES 3.20, 4.50): the arithmetic that computes a precise variable's value is decorated NoContraction, and the
// compiler's contraction leaves its multiply and add apart where it fuses the same expression in an ordinary variable.

@testable import GLSL
import ShaderCompiler
import Testing

private let vertexShader = "attribute vec4 p; varying vec4 x; void main() { x = p; gl_Position = p; }"

private func fragmentSource(_ qualifier: String, statement: String = "") -> String {
  """
  precision highp float;
  varying vec4 x;
  void main() {
    \(qualifier) float r = x.x * x.y + x.z;
    \(statement)
    gl_FragColor = vec4(r, 0.0, 0.0, 1.0);
  }
  """
}

/// How many fused multiply-adds the optimised IR of the fragment stage holds.
private func fusedCount(_ fs: String) throws -> Int {
  let p = try linkProgram(vertexShader, fs)
  let m = try lowerAndCompile(p, .fragment, run: false)[2].1
  var n = 0
  for f in m.functions { for b in f.blocks { for i in b.insts where f.insts[i].op == .fma { n += 1 } } }
  return n
}

/// The SPIR-V's NoContraction decorations (OpDecorate, word count 3, decoration 42).
private func noContractionCount(_ fs: String) throws -> Int {
  let words = try linkProgram(vertexShader, fs).fragmentSPIRV
  var n = 0
  var at = 5
  while at < words.count {
    let len = Int(words[at] >> 16)
    if words[at] & 0xFFFF == 71 && len == 3 && words[at + 2] == 42 { n += 1 }
    at += max(len, 1)
  }
  return n
}

@Suite struct PreciseTests {
  @Test func preciseDecoratesTheArithmeticOfItsValue() throws {
    #expect(try noContractionCount(fragmentSource("precise")) == 2)
    #expect(try noContractionCount(fragmentSource("")) == 0)
  }

  @Test func contractionLeavesAPreciseProductAndSumApart() throws {
    #expect(try fusedCount(fragmentSource("")) > 0)
    #expect(try fusedCount(fragmentSource("precise")) == 0)
  }

  @Test func aPreciseStatementNamesVariablesDeclaredBefore() throws {
    let fs = """
      precision highp float;
      varying vec4 x;
      void main() {
        float r;
        precise r;
        r = x.x * x.y + x.z;
        gl_FragColor = vec4(r, 0.0, 0.0, 1.0);
      }
      """
    #expect(try noContractionCount(fs) == 2)
    #expect(try fusedCount(fs) == 0)
  }

  @Test func aCompoundAssignmentToAPreciseVariableIsPrecise() throws {
    let fs = fragmentSource("precise", statement: "r += x.w * x.y;")
    #expect(try noContractionCount(fs) == 4)
  }

  @Test func preciseIsAnOrdinaryNameElsewhere() throws {
    let fs = "precision highp float; varying vec4 x; void main() { float precise = x.x; gl_FragColor = vec4(precise); }"
    #expect(compileLog(fs, .fragment) == nil)
  }
}
