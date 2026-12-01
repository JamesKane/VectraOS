// SPDX-License-Identifier: BSD-3-Clause

// SPIR-V to IR, continued: the GLSL.std.450 interpolation functions (InterpolateAtCentroid, InterpolateAtSample and
// InterpolateAtOffset), which evaluate a fragment input at another position than the fragment's own (valhall 12c.5.7).
//
// The interpolant is a pointer to an input variable, to an element of an input array or to a component of a vector input,
// followed symbolically (`Sym`) like a load of the input. Each component the result needs is one `interp`; a vector's
// computed component is picked from all of them, as a load picks it.
//
// The position word the hardware wants (12c.5.7):
//  - at a sample, the sample number in bits 16 to 23 (the word's high half holds the number, its low half is zero);
//  - at an offset, two signed 16-bit fixed-point values with eight fractional bits, x in the low half and y in the high
//    half, measured from the pixel's top-left corner: the centre is (128, 128). The API's offset from the centre is
//    scaled by 256, offset by 128 and converted to an integer, rounding toward zero.
// The input's own qualifiers don't matter: the position is the function's, whatever the input says (a Centroid or
// Sample input interpolated at a sample is the value at that sample).

extension Lowerer {
  mutating func lowerInterpolation(_ i: SPIRVInstruction, _ n: Int) throws(CompileError) {
    let o = i.operands
    guard stageModel == 4 else { throw fail(i, "an interpolation function outside a fragment shader") }
    guard o.count == (n == 76 ? 3 : 4) else { throw fail(i, "GLSL.std.450 \(glslNames[n]) has the wrong number of operands") }
    if m.variableIndex[Int(o[2])] >= 0 { _ = try leaves(o[2], i) }
    guard let s = sym[Int(o[2])], s.builtin < 0, s.stage >= 0, s.elements.isEmpty || s.element >= 0 else {
      throw fail(i, "the interpolant of \(glslNames[n]) is not a fragment input (or an element of an input array, or a component of a vector)")
    }
    let stages = s.elements.isEmpty ? [s.stage] : s.elements
    for st in stages {
      let v = out.inputs[st]
      guard !v.flat, v.type.element == .f32 else { throw fail(i, "the interpolant of \(glslNames[n]) is Flat or not a float") }
      guard !v.noPerspective else {
        throw fail(i, "\(glslNames[n]) of a NoPerspective input: the weight the hardware scales it by is taken at the pixel's centre (12c.5.6)")
      }
    }
    let v = out.inputs[stages[0]]
    var mode = InterpMode.centroid
    var word: [ValueID] = []
    if n == 77 {
      mode = InterpMode.sample
      let k = try val(o[3], i)
      guard f.type(k) == .i32 else { throw fail(i, "the sample number is not a 32-bit integer") }
      word = [emit(.shl, .i32, [k, f.splat(.i32, 16)])]
    } else if n == 78 {
      mode = InterpMode.offset
      let d = try val(o[3], i)
      guard f.type(d) == .vector(.f32, 2) else { throw fail(i, "the offset is not a vector of two floats") }
      var packed: [ValueID] = []
      for k in 0..<2 {
        let e = emit(.extract, .f32, [d], imm: k)
        let scaled = emit(.fma, .f32, [e, f.splat(.f32, floatBits(.f32, 256)), f.splat(.f32, floatBits(.f32, 128))])
        packed.append(emit(.fptosi, .i32, [scaled]))
      }
      let lo = emit(.and, .i32, [packed[0], f.splat(.i32, 0xFFFF)])
      let hi = emit(.shl, .i32, [packed[1], f.splat(.i32, 16)])
      word = [emit(.or, .i32, [lo, hi])]
    }
    let lanes = v.type.lanes
    var res = -1
    for (en, st) in stages.enumerated() {
      var r: ValueID
      if s.dynamic >= 0 {
        r = emit(.interp, .f32, word, imm: st, imm2: mode << 8)
        for k in 1..<s.width {
          let isK = emit(.icmp, .bool, [s.dynamic, f.splat(.i32, UInt64(k))], imm: ICmpPred.eq)
          let c = emit(.interp, .f32, word, imm: st, imm2: k | mode << 8)
          r = emit(.select, .f32, [isK, c, r])
        }
      } else if s.component >= 0 {
        r = emit(.interp, .f32, word, imm: st, imm2: s.component | mode << 8)
      } else if lanes == 1 {
        r = emit(.interp, .f32, word, imm: st, imm2: mode << 8)
      } else {
        var cs: [ValueID] = []
        for k in 0..<lanes { cs.append(emit(.interp, .f32, word, imm: st, imm2: k | mode << 8)) }
        r = emit(.vecbuild, .vector(.f32, lanes), cs)
      }
      if en == 0 {
        res = r
      } else {
        let isEn = emit(.icmp, .bool, [s.element, f.splat(.i32, UInt64(en))], imm: ICmpPred.eq)
        res = emit(.select, f.type(r), [isEn, r, res])
      }
    }
    let rt = try irType(i.type, i)
    guard f.type(res) == rt else { throw fail(i, "the result has type \(rt.name), the interpolant's is \(f.type(res).name)") }
    lv[Int(i.result)] = [res]
  }

  /// A load through a followed pointer to a stage input: the one value, or, for a computed element or component, all the candidates and
  /// a chain of selects (an index out of range gives the first).
  mutating func loadInput(_ s: Sym, _ t: IRType) -> ValueID {
    let stages = s.elements.isEmpty ? [s.stage] : s.elements
    var res = -1
    for (en, st) in stages.enumerated() {
      var r: ValueID
      if s.dynamic >= 0 {
        r = emit(.stageIn, t, [], imm: st, imm2: 0)
        for k in 1..<s.width {
          let isK = emit(.icmp, .bool, [s.dynamic, f.splat(.i32, UInt64(k))], imm: ICmpPred.eq)
          r = emit(.select, t, [isK, emit(.stageIn, t, [], imm: st, imm2: k), r])
        }
      } else {
        r = emit(.stageIn, t, [], imm: st, imm2: s.component)
      }
      if en == 0 {
        res = r
      } else {
        let isEn = emit(.icmp, .bool, [s.element, f.splat(.i32, UInt64(en))], imm: ICmpPred.eq)
        res = emit(.select, t, [isEn, r, res])
      }
    }
    return res
  }
}
