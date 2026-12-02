// SPDX-License-Identifier: BSD-3-Clause

// Blend shaders of pure integer targets (valhall 09 sections 9.10 and 9.12.1): the fragment shader that writes integers and
// calls the blend shader, run on the interpreter over a raw tile of every format its 32-bit pixel holds, against the bits
// themselves: a channel the mask keeps is the destination's, a channel it writes is the operation on the source's and the
// destination's bits in the channel's width.

import MaliCore
import ShaderTestKit
import Testing
import ValhallBackend
import ValhallBridge
import ValhallISA

private func integerFragment(signed: Bool) -> String {
  let scalar = signed ? "%int" : "%uint"
  return """
    OpCapability Shader
    OpMemoryModel Logical GLSL450
    OpEntryPoint Fragment %main "main" %col %in
    OpExecutionMode %main OriginUpperLeft
    OpDecorate %col Location 0
    OpDecorate %in Location 0
    OpDecorate %in Flat
    \(Corpus.graphicsPrelude)
    %v4i = OpTypeVector \(scalar) 4
    %ptr_out_v4i = OpTypePointer Output %v4i
    %ptr_in_v4i = OpTypePointer Input %v4i
    %col = OpVariable %ptr_out_v4i Output
    %in = OpVariable %ptr_in_v4i Input
    %main = OpFunction %void None %fn
    %entry = OpLabel
    %c = OpLoad %v4i %in
    OpStore %col %c
    OpReturn
    OpFunctionEnd
    """
}

private struct Rng {
  var s: UInt64
  mutating func next() -> UInt64 {
    s = s &* 6364136223846793005 &+ 1442695040888963407
    return s >> 33
  }
}

private func widths(_ f: IntegerColour) -> [Int] { f.isPacked ? [10, 10, 10, 2] : [Int](repeating: f.bits, count: f.components) }

/// The formats the interpreter's 32-bit pixel holds.
private let formats: [IntegerColour] = [
  IntegerColour(components: 1, bits: 8, isSigned: false), IntegerColour(components: 1, bits: 8, isSigned: true),
  IntegerColour(components: 2, bits: 8, isSigned: true), IntegerColour(components: 3, bits: 8, isSigned: false),
  IntegerColour(components: 4, bits: 8, isSigned: false), IntegerColour(components: 4, bits: 8, isSigned: true),
  IntegerColour(components: 1, bits: 16, isSigned: false), IntegerColour(components: 2, bits: 16, isSigned: true),
  IntegerColour(components: 1, bits: 32, isSigned: false), IntegerColour(components: 1, bits: 32, isSigned: true),
  IntegerColour.packed1010102(isSigned: false), IntegerColour.packed1010102(isSigned: true),
]

private func calling(signed: Bool) throws -> CompiledGraphicsShader {
  var o = BackendOptions()
  o.blendShaders = true
  return try compileGraphicsText(integerFragment(signed: signed), options: o)
}

/// A channel's bits: the value's low `w` bits.
private func field(_ v: UInt32, _ w: Int) -> UInt64 { UInt64(v) & (w == 32 ? 0xFFFF_FFFF : (1 << UInt64(w)) - 1) }

/// A random in-range value of a channel, as the 32-bit word the fragment shader writes.
private func value(_ r: inout Rng, width w: Int, signed: Bool) -> UInt32 {
  let bits = UInt32(truncatingIfNeeded: r.next() ^ (r.next() << 16))
  guard w < 32 else { return bits }
  let low = UInt32(field(bits, w))
  if signed && low & (1 << UInt32(w - 1)) != 0 { return low | ~UInt32((1 << UInt64(w)) - 1) }
  return low
}

/// What a lane's pixel is after the shader, by the bits: the channels the mask writes are the operation on the fields.
private func expectedPixel(
  _ f: IntegerColour, mask: UInt32, logic: LogicOperation?, source: [UInt32], dest: UInt32
) -> UInt32 {
  var pixel: UInt64 = 0
  var shift: UInt64 = 0
  for (k, w) in widths(f).enumerated() {
    let d = field(dest >> UInt32(shift), w)
    let s = field(source[k], w)
    var out = d
    if mask & (1 << UInt32(k)) != 0 {
      let r = logic?.apply(UInt32(truncatingIfNeeded: s), UInt32(truncatingIfNeeded: d)) ?? UInt32(truncatingIfNeeded: s)
      out = field(r, w)
    }
    pixel |= out << shift
    shift += UInt64(w)
  }
  return UInt32(truncatingIfNeeded: pixel)
}

private func run(
  _ spec: BlendShaderSpec, _ f: IntegerColour, source: [[UInt32]], dest: [UInt32]
) throws -> [UInt32] {
  let fs = try calling(signed: f.isSigned)
  let blend = try ValhallBackend.compileBlendShader(spec)
  var input = FragmentInput()
  input.flat = { _, lane in source[lane] }
  for l in 0..<16 { input.tile[l][0] = dest[l] }
  let r = try HostRun.fragment(fs, input: input, blendShaders: [0: blend])
  return (0..<16).map { r.tile[$0][0] ?? 0 }
}

private func check(_ f: IntegerColour, mask: UInt32, logic: LogicOperation?, seed: UInt64, _ what: String) throws {
  let spec = BlendShaderSpec(renderTarget: 0, writeMask: mask, logic: logic, integer: f)
  var rng = Rng(s: seed)
  var source: [[UInt32]] = []
  var dest: [UInt32] = []
  let ws = widths(f)
  for l in 0..<16 {
    var s: [UInt32] = []
    for k in 0..<4 { s.append(k < ws.count ? value(&rng, width: ws[k], signed: f.isSigned) : 0) }
    if l == 4 { s = [UInt32](repeating: 0, count: 4) }
    source.append(s)
    var d = UInt32(truncatingIfNeeded: rng.next() ^ (rng.next() << 16))
    if l == 4 { d = 0 }
    if l == 5 { d = 0xFFFF_FFFF }
    dest.append(d)
  }
  let got = try run(spec, f, source: source, dest: dest)
  let used = f.isPacked ? 32 : ws.count * f.bits
  let keep: UInt32 = used == 32 ? 0xFFFF_FFFF : (1 << UInt32(used)) - 1
  for l in 0..<16 {
    let want = expectedPixel(f, mask: spec.writeMask, logic: logic, source: source[l], dest: dest[l])
    // The pixel's bytes past the format's own are the destination's.
    let wantAll = want & keep | dest[l] & ~keep
    #expect(got[l] & keep == wantAll & keep, "\(what) lane \(l): got 0x\(String(got[l], radix: 16)), want 0x\(String(wantAll, radix: 16)) (source \(source[l]), dest 0x\(String(dest[l], radix: 16)))")
  }
}

@Suite struct IntegerBlendShaderTests {
  @Test func everyLogicOperationIsBitwiseOnEveryFormat() throws {
    for f in formats {
      for op in LogicOperation.allCases where op != .noop {
        try check(f, mask: 0xF, logic: op, seed: 3, "\(f) \(op)")
      }
    }
  }

  @Test func aPartialMaskKeepsTheDestinationsChannels() throws {
    for f in formats {
      let full: UInt32 = (1 << UInt32(f.components)) - 1
      for mask in 1..<full + 1 where mask != full {
        try check(f, mask: mask, logic: nil, seed: 11, "\(f) mask \(mask)")
      }
    }
  }

  @Test func aLogicOperationUnderAPartialMask() throws {
    let f = IntegerColour(components: 4, bits: 8, isSigned: true)
    for op in [LogicOperation.xor, .and, .orReverse, .nand, .clear, .set, .copyInverted] {
      for mask in [UInt32(1), 2, 5, 10, 14] {
        try check(f, mask: mask, logic: op, seed: 5, "\(op) mask \(mask)")
      }
    }
  }

  @Test func theShaderLoadsTheDestinationOnlyWhenTheResultDependsOnIt() throws {
    let f = IntegerColour(components: 2, bits: 16, isSigned: false)
    let copyInverted = try ValhallBackend.compileBlendShader(BlendShaderSpec(logic: .copyInverted, integer: f))
    #expect(!copyInverted.loadsDestination && !copyInverted.listing.contains("LD_TILE"))
    let xor = try ValhallBackend.compileBlendShader(BlendShaderSpec(logic: .xor, integer: f))
    #expect(xor.loadsDestination && xor.listing.contains("LD_TILE.u32.v4"), "\(xor.listing)")
    let masked = try ValhallBackend.compileBlendShader(BlendShaderSpec(writeMask: 1, integer: f))
    #expect(masked.loadsDestination)
    let signed = try ValhallBackend.compileBlendShader(
      BlendShaderSpec(writeMask: 1, integer: IntegerColour(components: 2, bits: 16, isSigned: true)))
    #expect(signed.listing.contains("LD_TILE.s32.v4"), "\(signed.listing)")
  }

  @Test func aTargetThatIsWrittenNothingStoresTheDestinationAsItWas() throws {
    for f in formats {
      try check(f, mask: 0, logic: nil, seed: 21, "\(f) no channel")
      try check(f, mask: 0xF, logic: .noop, seed: 22, "\(f) no-op")
    }
    let f = IntegerColour(components: 1, bits: 32, isSigned: false)
    for spec in [BlendShaderSpec(writeMask: 0, integer: f), BlendShaderSpec(logic: .noop, integer: f)] {
      let blend = try ValhallBackend.compileBlendShader(spec)
      #expect(blend.loadsDestination && spec.readsDestination, "\(blend.listing)")
    }
  }

  /// A 32-bit float target is raw too: its bits pass through whole or masked (the interpreter's pixel holds R32F), the destination
  /// of a masked write is loaded as floats (f32, so the conversion of a float format is the identity), and the operand names R32F,
  /// RG32F or RGBA32F.
  @Test func aFloat32TargetKeepsOrWritesItsBitsAndLoadsItsDestinationAsFloats() throws {
    let r32f = IntegerColour.float32(components: 1)
    try check(r32f, mask: 1, logic: nil, seed: 31, "r32float written")
    try check(r32f, mask: 0, logic: nil, seed: 32, "r32float no channel")
    let masked = try ValhallBackend.compileBlendShader(BlendShaderSpec(writeMask: 1, integer: IntegerColour.float32(components: 2)))
    #expect(masked.loadsDestination && masked.listing.contains("LD_TILE.f32.v4"), "\(masked.listing)")
    let rgba = BlendShaderSpec(renderTarget: 2, writeMask: 0xF, integer: IntegerColour.float32(components: 4))
    #expect(rgba.conversionWord == 191 << 12 && rgba.opaqueOperand >> 32 == UInt64(191 << 12))
    #expect(BlendShaderSpec(integer: IntegerColour.float32(components: 1)).conversionWord == 167 << 12 | 16)
  }

  @Test func theShaderEndsWithTheBlendOfTheFormatsOwnOperand() throws {
    let f = IntegerColour(components: 3, bits: 8, isSigned: false)
    let spec = BlendShaderSpec(renderTarget: 1, writeMask: 5, integer: f)
    let blend = try ValhallBackend.compileBlendShader(spec)
    let list = blend.listing.split(whereSeparator: { $0.isNewline }).map(String.init)
    #expect(list.contains { $0.hasPrefix("BLEND") && $0.contains("auto32") }, "\(blend.listing)")
    // The operand is the opaque descriptor of three components of render target 1, in a pair loaded just before.
    #expect(spec.opaqueOperand & 0xFFFF_FFFF == UInt64(1 | 2 << 3 | 1 << 16))
  }
}
