// SPDX-License-Identifier: BSD-3-Clause

// Review (component review, wave 3: graphics/glsl): one check for each defect found. Each is expected to FAIL on the
// tree it was written against. A check marked "runs alone" traps or exhausts the stack, so it takes the process down:
// run it by itself (`--filter GLSLReviewTests/<name>`).

@testable import GLSL

import Testing

/// On a thread of 64 MB (`onBigStack`): a debug build's frames are many times a release build's, and the limits that
/// refuse these programs are measured for a stack of a megabyte or two, not the 512 KB of a test thread.
private func glslCompile(_ src: String, _ stage: GLSLStage = .fragment) -> String? {
  onBigStack {
    switch compile(source: Array(src.utf8), stage: stage) {
    case .success: return nil
    case .failure(let e): return e.log
    }
  }
}

private let fragHead = "precision mediump float;\n"

@Suite struct GLSLReviewTests {
  // MARK: preprocessor

  /// R1 (runs alone: traps). C and GLSL's #if: Int64.min / -1 overflows. Preprocessor.swift ExprParser.parse, the `/` and
  /// `%` arm (`lhs / rhs`). Spec: the expression is evaluated, or rejected; it never ends the process.
  @Test func ifDivideMinByMinusOne() {
    let src = "#if (-9223372036854775807 - 1) / -1\n#endif\nvoid main() {}\n"
    _ = glslCompile(src, .vertex)
    #expect(Bool(true))  // reached only if no trap
  }

  /// R2 (runs alone: traps). `#line` with a huge number: `line[j].at.line += lineDelta` overflows on the third line.
  @Test func lineDirectiveOverflow() {
    let src = "#line 9223372036854775807\nvoid main() {\n}\n"
    _ = glslCompile(src, .vertex)
    #expect(Bool(true))
  }

  /// R3 (runs alone: crashes at 2^16 tokens, cause not located; at 12 levels it compiles). Nested macros doubling: 16 lines make 2^16 tokens.
  /// Preprocessor.expand has no limit on the expansion's size. Expected: an error in the info log.
  @Test func macroExpansionBomb() {
    var src = "#define A0 1\n"
    for i in 1...16 { src += "#define A\(i) (A\(i - 1) + A\(i - 1))\n" }
    src += "void main() { float x = float(A16); }\n"
    let log = glslCompile(src, .vertex)
    #expect(log != nil, "a source of 1 KB expanded to 4096 tokens and compiled")
  }

  /// R4 (runs alone: stack overflow). Parenthesis nesting of 300,000: Parser.primary recurses with no depth limit
  /// (Check.swift primary/expression/assignment/conditional/binary/unary).
  @Test func deepParentheses() {
    let n = 300_000
    let src = "void main() { float x = " + String(repeating: "(", count: n) + "1.0" + String(repeating: ")", count: n) + "; }\n"
    let log = glslCompile(src, .vertex)
    #expect(log != nil)
  }

  /// R5 (runs alone: stack overflow). Nested blocks: Parser.statement recurses per `{`.
  @Test func deepBlocks() {
    let n = 300_000
    let src = "void main() " + String(repeating: "{", count: n) + String(repeating: "}", count: n) + "\n"
    #expect(glslCompile(src, .vertex) != nil)
  }

  /// R6 (runs alone: stack overflow). #if with nested parentheses: ExprParser.parse/primary recurse per level.
  @Test func deepIfParentheses() {
    let n = 300_000
    let src = "#if " + String(repeating: "(", count: n) + "1" + String(repeating: ")", count: n) + "\nvoid main() {}\n#endif\n"
    #expect(glslCompile(src, .vertex) != nil)
  }

  // MARK: front end rules

  /// R7. Section 4.3 / 6.1: a `const in` parameter cannot be written. Parser.functionDeclaration sets
  /// `v.storage = .param` for const (a no-op), so Check.lvalue lets the write through.
  @Test func constParameterIsReadOnly() {
    let log = glslCompile(fragHead + "float f(const in float x) { x = 2.0; return x; }\nvoid main() { gl_FragColor = vec4(f(1.0)); }\n")
    #expect(log != nil, "assignment to a const parameter was accepted")
  }

  /// R8 (runs alone: stack overflow). Reading or writing `v.xy[i]` (a swizzle indexed by a value that is not a constant)
  /// is valid GLSL ES 1.00 (a swizzle is an l-value, and a vector indexes by any int). CodeGenExpr.value(.index) calls
  /// CodeGen.ref(.index), whose swizzle arm falls out of the switch when the index is not constant (CodeGen.swift
  /// `// A swizzle indexed`), and `ref`'s last line calls `value(e)` on the same expression: infinite recursion.
  @Test func swizzleIndexedByUniform() throws {
    let vs = "attribute vec4 p; uniform int i; varying vec4 c;\nvoid main() { vec4 v = p; v.xy[i] = 2.0; c = v; gl_Position = v; }\n"
    let fs = "precision mediump float; varying vec4 c;\nvoid main() { gl_FragColor = c; }\n"
    let p = try linkProgram(vs, fs)
    #expect(!p.vertexSPIRV.isEmpty)
  }

  /// R9. A call of a user void function makes `OpUndef %void` (CodeGenExpr.value `.call`: `inline(f, args) ??
  /// b.undef(ty(e.type))`, e.type void). SPIR-V forbids an undefined value of type void; spirv-val rejects the module.
  @Test func voidCallMakesNoUndefOfVoid() throws {
    let vs = "attribute vec4 p;\nvoid main() { gl_Position = p; }\n"
    let fs = "precision mediump float; uniform float u;\nvoid f(inout float x) { x += 1.0; }\nvoid main() { float a = u; f(a); gl_FragColor = vec4(a); }\n"
    let w = try linkProgram(vs, fs).fragmentSPIRV
    var voidID: UInt32? = nil
    var i = 5
    while i < w.count {
      let n = Int(w[i] >> 16)
      let op = w[i] & 0xFFFF
      if op == 19 { voidID = w[i + 1] }  // OpTypeVoid
      if op == 1, let v = voidID, w[i + 1] == v { Issue.record("OpUndef of type void at word \(i)") }  // OpUndef
      i += max(n, 1)
    }
  }

  /// R10. A decimal integer constant too large for an int wraps without a message: 2147483648 is INT_MIN and 4294967295
  /// is -1 (Check.swift `number`: accepts up to 0xFFFFFFFF for every base and `Int32(bitPattern:)`). GLSL ES 1.00 4.1.3
  /// leaves the range of an int to the precision (highp: at least 2^16 in magnitude); a positive literal must not become
  /// negative. (GLSL ES 3.00 makes it an error. From memory.)
  @Test func decimalLiteralDoesNotWrapNegative() {
    let log = glslCompile("void main() { int b = 2147483648; gl_Position = vec4(float(b)); }\n", .vertex)
    #expect(log != nil, "2147483648 compiled, as -2147483648")
  }

  /// R11. GLSL ES 1.00 3.4: `#extension` must come before any non-preprocessor token (from memory). Preprocessor.swift
  /// `extensionDirective` does not check.
  @Test func extensionAfterTokens() {
    let log = glslCompile("precision mediump float;\n#extension GL_OES_standard_derivatives : enable\nvoid main() {}\n")
    #expect(log != nil, "#extension after a declaration was accepted")
  }

  /// R12 (runs alone: stack overflow). Function-like macro arguments nested a hundred thousand deep: Preprocessor.expand
  /// recurses (`expandedArgs.append(expand(a))`) with no depth limit.
  @Test func deepMacroArguments() {
    let n = 100_000
    let src = "#define F(x) x\nint a = " + String(repeating: "F(", count: n) + "1" + String(repeating: ")", count: n) + ";\nvoid main() {}\n"
    _ = glslCompile(src, .vertex)
    #expect(Bool(true))
  }

  /// R13. Inlining every call copies a body once a call: a source of a few hundred bytes makes 2^16 copies. GL allows
  /// such a program (no recursion), but nothing bounds the output (CodeGen.inline, no limit). Expected: a link error, or
  /// a module that is not millions of words.
  @Test func inliningBlowUp() throws {
    var fs = "precision mediump float; uniform float u;\nfloat f0(float x) { return x * 1.5 + u; }\n"
    let depth = 16
    for i in 1...depth { fs += "float f\(i)(float x) { return f\(i - 1)(x) + f\(i - 1)(x + 1.0); }\n" }
    fs += "void main() { gl_FragColor = vec4(f\(depth)(u)); }\n"
    let vs = "attribute vec4 p;\nvoid main() { gl_Position = p; }\n"
    let source = fs
    let words = onBigStack { (try? linkProgram(vs, source))?.fragmentSPIRV.count }
    if let n = words { #expect(n < 1 << 18, "a \(fs.utf8.count)-byte shader made \(n) words") }
  }

  /// R14 (runs alone: traps). An array of structures that hold arrays: Layout.swift `std140` multiplies `stride *
  /// t.arraySize` with checked arithmetic and both sizes are up to 2^31 - 1: 2^35 * 2^31 overflows Int.
  @Test func uniformSizeOverflow() throws {
    let vs = "struct A { vec4 a[2147483647]; };\nuniform A x[2147483647];\nvoid main() { gl_Position = x[0].a[0]; }\n"
    let fs = "precision mediump float;\nvoid main() { gl_FragColor = vec4(1.0); }\n"
    do { _ = try linkProgram(vs, fs) } catch {}
    #expect(Bool(true))
  }
}
