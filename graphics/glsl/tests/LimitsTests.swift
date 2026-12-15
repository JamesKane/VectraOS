// SPDX-License-Identifier: BSD-3-Clause

// The front end's limits (glsl(2)), the defects the component review found in it, and the rules the fixes made: what must
// be refused with a log error and not a trap, a hang or a stack overflow, and the programs the limits leave alone.

import Foundation
@testable import GLSL
import Testing

final class BigStackBox<T>: @unchecked Sendable {
  var value: T?
}

/// Runs `body` on a thread with a 64 MB stack. A debug build's frames are many times a release build's, and a test
/// thread has 512 KB (macOS) to 8 MB.
func onBigStack<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T {
  let box = BigStackBox<T>()
  let done = DispatchSemaphore(value: 0)
  let t = Thread {
    box.value = body()
    done.signal()
  }
  t.stackSize = 64 << 20
  t.start()
  done.wait()
  return box.value!
}

/// `onBigStack` for a body that throws.
func onBigStackTrying<T: Sendable>(_ body: @escaping @Sendable () throws -> T) -> Result<T, any Error> {
  onBigStack { Result { try body() } }
}

private func log(_ src: String, _ stage: GLSLStage = .vertex) -> String? { compileLog(src, stage) }

private let vs = "attribute vec4 p;\nvoid main() { gl_Position = p; }\n"
private let fragHead = "precision mediump float;\n"

private func nested(_ open: String, _ inner: String, _ close: String, _ n: Int) -> String {
  String(repeating: open, count: n) + inner + String(repeating: close, count: n)
}

@Suite struct GLSLLimitsTests {
  // MARK: swizzles indexed by a value

  private let x = Varying(decl: "vec4 x", value: [0.5, -2, 3, 1.25])

  private func fragment(_ body: String) throws -> [[Float]] {
    try runFragment("precision highp float;\nvarying vec4 x;\nvoid main() {\n" + body + "\n}\n", varyings: [x])
  }

  @Test func swizzleIndexedByAValueReads() throws {
    // int(x.w) is 1: v.zy[1] is v.y, v.wx[1] is v.x, and a constant index still works.
    let body = "int i = int(x.w); vec4 v = vec4(1.0, 2.0, 3.0, 4.0); gl_FragColor = vec4(v.zy[i], v.wx[i], v.zyx[i + 1], v.wzyx[0]);"
    expectAll(try fragment(body), [2, 1, 1, 4], "v.zy[i]")
  }

  @Test func swizzleIndexedByAValueWrites() throws {
    let body = """
      int i = int(x.w);
      vec4 v = vec4(10.0, 20.0, 30.0, 40.0);
      v.zy[i] = 5.0;
      v.wx[i] += 1.0;
      v.wz[1 - i]++;
      gl_FragColor = v;
      """
    // i = 1: zy[1] is y, wx[1] is x, wz[0] is w.
    expectAll(try fragment(body), [11, 5, 30, 41], "v.zy[i] = 5.0")
  }

  @Test func swizzleIndexedByAValueAsAnOutArgument() throws {
    let fs = """
      precision highp float;
      varying vec4 x;
      void f(out float a) { a = 7.0; }
      void main() {
        int i = int(x.w);
        vec4 v = vec4(1.0);
        f(v.xz[i]);
        gl_FragColor = v;
      }
      """
    // xz[1] is z.
    expectAll(try runFragment(fs, varyings: [x]), [1, 1, 7, 1], "f(v.xz[i])")
  }

  // MARK: spirv-val

  @Test func theValidatorRefusesABadModule() {
    // The check is only worth its name if it can fail: a module with no capability and no entry point.
    guard SPIRVValidator.skipReason == nil else { return }
    #expect(SPIRVValidator.complaint([0x0723_0203, 0x0001_0000, 0, 1, 0], "empty") != nil)
  }

  // MARK: void calls

  @Test func aVoidCallMakesNoUndef() throws {
    // linkProgram runs spirv-val over both stages (when there is one); this program has a user void function called twice.
    let fs = fragHead + "uniform float u;\nvoid f(inout float x) { x += 1.0; }\nvoid main() { float a = u; f(a); f(a); gl_FragColor = vec4(a); }\n"
    let p = try linkProgram(vs, fs)
    validateModules(p)
    if let why = SPIRVValidator.skipReason { print("spirv-val skipped: \(why)") }
  }

  // MARK: the preprocessor

  @Test func overflowingIntegerOperatorsWrap() {
    // C leaves these undefined; they wrap, and the compile goes on (they trapped).
    for e in ["(-9223372036854775807 - 1) / -1", "(-9223372036854775807 - 1) % -1", "9223372036854775807 + 1", "9223372036854775807 * 2"] {
      #expect(log("#if \(e)\nvoid main() {}\n#endif\n") == nil, "#if \(e)")
    }
  }

  @Test func hugeLineNumbersAreRefused() throws {
    let l = try #require(log("#line 9223372036854775807\nvoid main() {\n}\n"))
    #expect(l.contains("too large"), "\(l)")
    let m = try #require(log("#line 2147483648\nvoid main() {\n}\n"))
    #expect(m.contains("too large"), "\(m)")
    #expect(log("#line 2147483647\nvoid main() {\n}\n") == nil)
    #expect(log("#line 7 2147483648\nvoid main() {\n}\n") != nil)
  }

  @Test func extensionAfterATokenIsRefused() throws {
    let l = try #require(log(fragHead + "#extension GL_OES_standard_derivatives : enable\nvoid main() {}\n", .fragment))
    #expect(l.contains("#extension must come before"), "\(l)")
    // Directives before it are fine, as are the macros that expand to nothing before any token.
    #expect(log("#define EMPTY\n#extension GL_OES_standard_derivatives : enable\nEMPTY\nprecision mediump float;\nvoid main() {}\n", .fragment) == nil)
  }

  @Test func aBackslashContinuesALineComment() {
    // The comment's next line is part of it, as a backslash continues any line.
    #expect(log("// a note \\\nthis is not code !!!\nvoid main() { gl_Position = vec4(0.0); }\n") == nil)
    #expect(log("// a note \\\r\nthis is not code !!!\r\nvoid main() { gl_Position = vec4(0.0); }\r\n") == nil)
    // Without the backslash it is code.
    #expect(log("// a note\nthis is not code !!!\nvoid main() { gl_Position = vec4(0.0); }\n") != nil)
    // The line count follows: the error is on line 4.
    let l = log("// a \\\n b \\\n c\nint = ;\nvoid main() {}\n") ?? ""
    #expect(l.contains("0:4:"), "\(l)")
  }

  @Test func macroLimits() throws {
    // Output: 2^17 tokens from 1 KB of source.
    var src = "#define A0 1\n"
    for i in 1...17 { src += "#define A\(i) (A\(i - 1) + A\(i - 1))\n" }
    src += "void main() { float x = float(A17); }\n"
    let l = try #require(log(src))
    #expect(l.contains("macro expansion makes more than"), "\(l)")
    // Depth: arguments of macros inside arguments of macros.
    let deep = "#define F(x) x\nint a = " + nested("F(", "1", ")", 100) + ";\nvoid main() {}\n"
    let d = try #require(onBigStack { log(deep) })
    #expect(d.contains("macro arguments nest more than 64"), "\(d)")
    let fits = "#define F(x) x\nint a = " + nested("F(", "1", ")", 60) + ";\nvoid main() {}\n"
    #expect(onBigStack { log(fits) } == nil)
  }

  @Test func preprocessorExpressionDepth() throws {
    let l = try #require(onBigStack { log("#if " + nested("(", "1", ")", 30_000) + "\nvoid main() {}\n#endif\n") })
    #expect(l.contains("nests more than 64"), "\(l)")
    #expect(onBigStack { log("#if " + nested("(", "1", ")", 60) + "\nvoid main() {}\n#endif\n") } == nil)
    let u = try #require(onBigStack { log("#if " + String(repeating: "!", count: 30_000) + "1\n#endif\nvoid main() {}\n") })
    #expect(u.contains("nests more than 64"), "\(u)")
    let t = try #require(onBigStack { log("#if " + String(repeating: "1 ? 1 : ", count: 30_000) + "1\n#endif\nvoid main() {}\n") })
    #expect(t.contains("nests more than 64"), "\(t)")
  }

  // MARK: the parser's limits

  @Test func sourceSizeLimit() throws {
    var big = [UInt8](repeating: 32, count: Limits.sourceBytes)
    big += Array("void main() {}".utf8)
    switch compile(source: big, stage: .vertex) {
    case .success: Issue.record("a source over 1 MiB compiled")
    case .failure(let e): #expect(e.log.contains("the limit is"), "\(e.log)")
    }
    var ok = [UInt8](repeating: 32, count: Limits.sourceBytes - 20)
    ok += Array("void main() {}".utf8)
    if case .failure(let e) = compile(source: ok, stage: .vertex) { Issue.record("a source of 1 MiB did not compile: \(e.log)") }
  }

  @Test func expressionNestingLimit() throws {
    for what in [
      "void main() { float x = " + nested("(", "1.0", ")", 30_000) + "; }\n",
      "void main() { float x = " + String(repeating: "-", count: 30_000) + "1.0; }\n",
      "void main() { float x = 1.0" + String(repeating: " + 1.0", count: 30_000) + "; }\n",
      "void main() { vec4 v; float x = v" + String(repeating: ".xyzw", count: 100) + ".x; }\n",
      "float f(float x) { return x; }\nvoid main() { float x = " + nested("f(", "1.0", ")", 30_000) + "; }\n",
      "void main() { float a[2]; float x = " + nested("a[", "0", "]", 30_000) + "; }\n",
      "void main() { float x = " + String(repeating: "true ? 1.0 : ", count: 30_000) + "1.0; }\n",
      "void main() { float x; " + String(repeating: "x = ", count: 30_000) + "1.0; }\n",
      "void main() { float x; " + String(repeating: "x++, ", count: 30_000) + "x; }\n",
    ] {
      let l = onBigStack { log(what) }
      #expect(l?.contains("more than 64") == true, "\(what.prefix(60)): \(l ?? "compiled")")
    }
    // What 64 allows: sixty levels, and a sum of sixty terms.
    #expect(onBigStack { log("void main() { float x = " + nested("(", "1.0", ")", 60) + "; }\n") } == nil)
    #expect(onBigStack { log("void main() { float x = 1.0" + String(repeating: " + 1.0", count: 60) + "; }\n") } == nil)
  }

  @Test func statementNestingLimit() throws {
    let l = try #require(onBigStack { log("void main() " + nested("{", "", "}", 30_000) + "\n") })
    #expect(l.contains("more than 64"), "\(l)")
    let i = try #require(onBigStack { log("void main() { " + String(repeating: "if (true) ", count: 30_000) + "; }\n") })
    #expect(i.contains("more than 64"), "\(i)")
    #expect(onBigStack { log("void main() " + nested("{", "", "}", 60) + "\n") } == nil)
  }

  @Test func structureLimits() throws {
    var src = "struct S0 { float a; };\n"
    for i in 1...70 { src += "struct S\(i) { S\(i - 1) a; };\n" }
    src += "void main() {}\n"
    let tooDeep = src
    let l = try #require(onBigStack { log(tooDeep) })
    #expect(l.contains("structures nest more than 64"), "\(l)")
    var ok = "struct S0 { float a; };\n"
    for i in 1...14 { ok += "struct S\(i) { S\(i - 1) a; S\(i - 1) b; };\n" }
    ok += "void main() { S14 s; }\n"
    // A tree of structures of more than 65,536 nodes, which every walk of the type would take.
    var big = "struct S0 { float a; };\n"
    for i in 1...20 { big += "struct S\(i) { S\(i - 1) a; S\(i - 1) b; };\n" }
    big += "void main() {}\n"
    let huge = big
    let h = try #require(onBigStack { log(huge) })
    #expect(h.contains("is too large"), "\(h)")
    let fits = ok
    #expect(onBigStack { log(fits) } == nil)
    let e = try #require(log("struct A { struct B { float f; } b; };\nvoid main() {}\n"))
    #expect(e.contains("cannot be defined inside a structure"), "\(e)")
  }

  @Test func arraySizeLimit() throws {
    let l = try #require(log("uniform vec4 a[65537];\nvoid main() {}\n"))
    #expect(l.contains("an array's size is limited to 65536"), "\(l)")
    let m = try #require(log("varying vec4 v[2147483647];\nvoid main() {}\n"))
    #expect(m.contains("limited to 65536"), "\(m)")
    #expect(log("uniform float a[65536];\nvoid main() {}\n") == nil)
    // A constant too big to make.
    let c = try #require(log("struct S { float a[65536]; };\nconst S s[65536] = S[65536](S(float[65536](1.0)));\nvoid main() {}\n"))
    #expect(c.contains("limited") || c.contains("too large") || c.contains("error"), "\(c)")
  }

  @Test func hugeUniformsAreRefusedBeforeTheyAreExpanded() throws {
    let fs = fragHead + "void main() { gl_FragColor = vec4(1.0); }\n"
    for decl in [
      "struct A { vec4 a[65536]; };\nuniform A x[65536];",
      "struct S { float a; };\nuniform S s[50000];",
      "struct S { sampler2D t[65536]; };\nuniform S s[65536];",
      "uniform vec4 u[65536];",
    ] {
      let src = decl + "\nvoid main() { gl_Position = vec4(1.0)\(decl.contains("sampler") ? " + texture2DLod(s[0].t[0], vec2(0.0), 0.0)" : decl.contains("uniform S s") ? " + vec4(s[0].a)" : decl.contains("uniform A") ? " + x[0].a[0]" : " + u[0]"); }\n"
      let v = try compileShader(src, .vertex)
      let f = try compileShader(fs, .fragment)
      do {
        _ = try link(vertex: v, fragment: f, attributeBindings: [])
        Issue.record("linked: \(decl)")
      } catch {
        #expect(error.log.contains("uniform"), "\(error.log)")
      }
    }
  }

  @Test func hugeVaryingsAreRefusedBeforeTheyAreExpanded() throws {
    let v = try compileShader("attribute vec4 p; varying vec4 v[65536];\nvoid main() { gl_Position = p; v[0] = p; }\n", .vertex)
    let f = try compileShader(fragHead + "varying vec4 v[65536];\nvoid main() { gl_FragColor = v[0]; }\n", .fragment)
    do {
      _ = try link(vertex: v, fragment: f, attributeBindings: [])
      Issue.record("linked")
    } catch {
      #expect(error.log.contains("varying 'v' needs 65536 vectors"), "\(error.log)")
    }
  }

  @Test func inlinedCodeLimit() throws {
    var fs = fragHead + "uniform float u;\nfloat f0(float x) { return x * 1.5 + u; }\n"
    for i in 1...20 { fs += "float f\(i)(float x) { return f\(i - 1)(x) + f\(i - 1)(x + 1.0); }\n" }
    fs += "void main() { gl_FragColor = vec4(f20(u)); }\n"
    do {
      let source = fs
      _ = try onBigStackTrying { try linkProgram(vs, source) }.get()
      Issue.record("a shader whose calls make 2^20 copies linked")
    } catch let e as TestFailure {
      #expect(e.description.contains("words once every call is inlined"), "\(e)")
    }
  }

  @Test func callDepthLimit() throws {
    var fs = fragHead + "uniform float u;\nfloat f0(float x) { return x + u; }\n"
    for i in 1...70 { fs += "float f\(i)(float x) { return f\(i - 1)(x) + 1.0; }\n" }
    fs += "void main() { gl_FragColor = vec4(f70(u)); }\n"
    do {
      let source = fs
      _ = try onBigStackTrying { try linkProgram(vs, source) }.get()
      Issue.record("calls 70 deep linked")
    } catch let e as TestFailure {
      #expect(e.description.contains("calls nest more than 64 deep"), "\(e)")
    }
  }

  @Test func aCostlyCallInALoopIsEstimatedOnce() throws {
    // 60 functions that each call the last twice: summing the cost of a call by walking it takes 2^60 steps.
    var fs = fragHead + "uniform float u;\nfloat f0(float x) { return x * u; }\n"
    for i in 1...60 { fs += "float f\(i)(float x) { return f\(i - 1)(x) + f\(i - 1)(x); }\n" }
    fs += "void main() { float s = 0.0; for (int i = 0; i < 4; i++) { s += f60(u); } gl_FragColor = vec4(s); }\n"
    let v = try compileShader(vs, .vertex)
    let f = try compileShader(fs, .fragment)
    let r = onBigStackTrying { try link(vertex: v, fragment: f, attributeBindings: []) }
    if case .failure(let e) = r, let g = e as? GLSLError { #expect(g.log.contains("inlined") || g.log.contains("nest"), "\(g.log)") }
  }

  // MARK: rules

  @Test func aConstParameterIsReadOnly() throws {
    let l = try #require(log(fragHead + "float f(const in float x) { x = 2.0; return x; }\nvoid main() { gl_FragColor = vec4(f(1.0)); }\n", .fragment))
    #expect(l.contains("cannot assign to a const parameter"), "\(l)")
    #expect(log(fragHead + "float f(const in float x) { return x + 1.0; }\nvoid main() { gl_FragColor = vec4(f(1.0)); }\n", .fragment) == nil)
    #expect(log(fragHead + "float f(in float x) { x = 2.0; return x; }\nvoid main() { gl_FragColor = vec4(f(1.0)); }\n", .fragment) == nil)
  }

  @Test func integerLiterals() throws {
    #expect(log("void main() { int b = 2147483647; gl_Position = vec4(float(b)); }\n") == nil)
    for lit in ["2147483648", "4294967295", "0xFFFFFFFF", "0x80000000", "037777777777"] {
      let l = try #require(log("void main() { int b = \(lit); gl_Position = vec4(float(b)); }\n"))
      #expect(l.contains("too large"), "\(lit): \(l)")
    }
    #expect(log("void main() { int b = 0x7FFFFFFF; gl_Position = vec4(float(b)); }\n") == nil)
    // A float constant past the range is infinity, as the page says.
    #expect(log("void main() { gl_Position = vec4(1e999); }\n") == nil)
  }

  @Test func overloadingABuiltIn() throws {
    // A signature the built-in does not have is an overload; the built-in's own are still there.
    let body = "gl_FragColor = vec4(sin(2), sin(0.0), sin(vec2(0.0)).y, length(vec2(3.0, 4.0)));"
    let fs = "precision highp float;\nfloat sin(int x) { return float(x) + 0.5; }\nvoid main() {\n" + body + "\n}\n"
    expectAll(try runFragment(fs), [2.5, 0, 0, 5], "overloaded sin")
    let same = try #require(log(fragHead + "float sin(float x) { return x; }\nvoid main() {}\n", .fragment))
    #expect(same.contains("is a built-in function and cannot be redeclared"), "\(same)")
    let genType = try #require(log(fragHead + "vec3 sin(vec3 x) { return x; }\nvoid main() {}\n", .fragment))
    #expect(genType.contains("cannot be redeclared"), "\(genType)")
    #expect(log(fragHead + "float texture2D(int x) { return 1.0; }\nvoid main() {}\n", .fragment) == nil)
  }

  @Test func aMatrixFromAMatrixIsRefused() throws {
    for e in ["mat3(mat4(1.0))", "mat4(mat2(1.0))", "mat2(mat2(1.0))"] {
      let l = try #require(log("void main() { gl_Position = vec4(\(e)[0][0]); }\n"))
      #expect(l.contains("a matrix cannot be constructed from a matrix"), "\(e): \(l)")
    }
    #expect(log("void main() { mat2 m = mat2(1.0); gl_Position = vec4(vec4(m)); }\n") == nil)
  }
}
