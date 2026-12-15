// SPDX-License-Identifier: BSD-3-Clause

// The bit, extended-arithmetic, float-decomposition and pack instructions, written out in the IR's own operations, as the
// division expansion is (ExpandDivision.swift): no pass or backend learns a new instruction. All are elementwise on vectors.
// Operands are 32 bits (PackDouble2x32 and UnpackDouble2x32 apart); other widths are refused by name.
//
// The edges, where SPIR-V and GLSL.std.450 define them or leave them open:
//
//   findLSB of 0, findUMsb of 0 and findSMsb of 0 or -1 are -1.
//   A bit field of count 0 is empty (an extract gives 0, an insert gives the base); count 32 at offset 0 is the whole word. A
//   field that leaves the word is undefined: it is taken modulo 32 here and never traps.
//   modf of an infinity gives a zero of its sign and the infinity; of a NaN, two NaNs.
//   frexp of a zero gives that zero and 0; a denormal is normalised first (a GPU that flushes it gives zero). Infinities and
//   NaNs give an unspecified pair.
//   ldexp is exact over the float's whole range, by three multiplications of powers of two; beyond it, zero or infinity.
//   FMod is x - y * floor(x / y) and FRem x - y * trunc(x / y), the product and difference fused; their precision is
//   inherited from those formulas, so an infinite y gives NaN.
//   The packs clamp to the format's range (a NaN goes to the low end) and round to nearest, ties to even.

extension Lowerer {
  private mutating func k(_ t: IRType, _ v: UInt32) -> ValueID { f.splat(t, UInt64(v)) }
  private mutating func op2(_ op: IROp, _ a: ValueID, _ b: ValueID) -> ValueID { emit(op, f.type(a), [a, b]) }
  private mutating func shr(_ a: ValueID, _ n: UInt32) -> ValueID { op2(.lshr, a, k(f.type(a), n)) }
  private mutating func shl(_ a: ValueID, _ n: UInt32) -> ValueID { op2(.shl, a, k(f.type(a), n)) }
  private mutating func andk(_ a: ValueID, _ m: UInt32) -> ValueID { op2(.and, a, k(f.type(a), m)) }
  private mutating func icmp(_ p: Int, _ a: ValueID, _ b: ValueID) -> ValueID {
    emit(.icmp, f.type(a).with(.bool), [a, b], imm: p)
  }
  private mutating func sel(_ c: ValueID, _ a: ValueID, _ b: ValueID) -> ValueID { emit(.select, f.type(a), [c, a, b]) }
  private mutating func cast(_ v: ValueID, _ s: Scalar) -> ValueID { emit(.bitcast, f.type(v).with(s), [v]) }

  /// An operand that must be a 32-bit integer (or, with `float`, a 32-bit float), scalar or vector.
  private mutating func word(_ id: UInt32, _ i: SPIRVInstruction, float: Bool = false) throws(CompileError) -> ValueID {
    let v = try val(id, i)
    guard f.type(v).scalarKind == (float ? .f32 : .i32) else {
      throw fail(i, "only 32-bit \(float ? "float" : "integer") operands are supported")
    }
    return v
  }

  private mutating func bitCount(_ v: ValueID) -> ValueID {
    let t = f.type(v)
    var x = op2(.isub, v, andk(shr(v, 1), 0x5555_5555))
    x = op2(.iadd, andk(x, 0x3333_3333), andk(shr(x, 2), 0x3333_3333))
    x = andk(op2(.iadd, x, shr(x, 4)), 0x0f0f_0f0f)
    return shr(op2(.imul, x, k(t, 0x0101_0101)), 24)
  }

  private mutating func bitReverse(_ v: ValueID) -> ValueID {
    var x = v
    for (n, m) in [(UInt32(1), UInt32(0x5555_5555)), (2, 0x3333_3333), (4, 0x0f0f_0f0f), (8, 0x00ff_00ff)] {
      x = op2(.or, andk(shr(x, n), m), shl(andk(x, m), n))
    }
    return op2(.or, shr(x, 16), shl(x, 16))
  }

  private mutating func findUMsb(_ v: ValueID) -> ValueID {
    var x = v
    for n in [UInt32(1), 2, 4, 8, 16] { x = op2(.or, x, shr(x, n)) }
    return op2(.isub, bitCount(x), k(f.type(v), 1))
  }

  /// The low `count` bits set.
  private mutating func fieldMask(_ count: ValueID) -> ValueID {
    let t = f.type(count)
    let part = op2(.isub, op2(.shl, k(t, 1), andk(count, 31)), k(t, 1))
    return sel(icmp(ICmpPred.uge, count, k(t, 32)), k(t, .max), part)
  }

  /// A bit field's offset or count (a scalar of any integer width) as the base's shape.
  private mutating func fieldOperand(_ id: UInt32, _ t: IRType, _ i: SPIRVInstruction) throws(CompileError) -> ValueID {
    let v = try val(id, i)
    guard case .scalar(let s) = f.type(v), s.isInt else { throw fail(i, "the offset and count are integer scalars") }
    return splatValue(offsetValue(v, signed: false, to: .i32), to: t)
  }

  /// The high word of the unsigned product, from 16-bit halves.
  private mutating func mulHigh(_ a: ValueID, _ b: ValueID) -> ValueID {
    let al = andk(a, 0xffff), ah = shr(a, 16), bl = andk(b, 0xffff), bh = shr(b, 16)
    let ll = op2(.imul, al, bl), lh = op2(.imul, al, bh), hl = op2(.imul, ah, bl), hh = op2(.imul, ah, bh)
    let mid = op2(.iadd, op2(.iadd, shr(ll, 16), andk(lh, 0xffff)), andk(hl, 0xffff))
    return op2(.iadd, op2(.iadd, hh, shr(lh, 16)), op2(.iadd, shr(hl, 16), shr(mid, 16)))
  }

  private mutating func remainder(_ x: ValueID, _ y: ValueID, _ round: IROp) -> ValueID {
    let t = f.type(x)
    let n = emit(round, t, [op2(.fdiv, x, y)])
    return emit(.fma, t, [emit(.fneg, t, [n]), y, x])
  }

  /// The integer and float-remainder instructions of the SPIR-V core.
  mutating func lowerBitOp(_ i: SPIRVInstruction) throws(CompileError) {
    let o = i.operands
    let need: Int
    switch i.op {
    case Op.bitCount, Op.bitReverse, Op.quantizeToF16: need = 1
    case Op.bitFieldUExtract, Op.bitFieldSExtract: need = 3
    case Op.bitFieldInsert: need = 4
    default: need = 2
    }
    guard o.count == need else { throw fail(i, "needs \(need) operands") }
    let result: [ValueID]
    switch i.op {
    case Op.bitCount: result = [bitCount(try word(o[0], i))]
    case Op.bitReverse: result = [bitReverse(try word(o[0], i))]
    case Op.bitFieldUExtract, Op.bitFieldSExtract:
      let base = try word(o[0], i)
      let t = f.type(base)
      let off = try fieldOperand(o[1], t, i)
      let count = try fieldOperand(o[2], t, i)
      if i.op == Op.bitFieldUExtract {
        result = [op2(.and, op2(.lshr, base, andk(off, 31)), fieldMask(count))]
      } else {
        let left = andk(op2(.isub, op2(.isub, k(t, 32), off), count), 31)
        let right = andk(op2(.isub, k(t, 32), count), 31)
        let r = op2(.ashr, op2(.shl, base, left), right)
        result = [sel(icmp(ICmpPred.eq, count, k(t, 0)), k(t, 0), r)]
      }
    case Op.bitFieldInsert:
      let base = try word(o[0], i), insert = try word(o[1], i)
      let t = f.type(base)
      let off = andk(try fieldOperand(o[2], t, i), 31)
      let mask = op2(.shl, fieldMask(try fieldOperand(o[3], t, i)), off)
      let kept = op2(.and, base, emit(.not, t, [mask]))
      result = [op2(.or, kept, op2(.and, op2(.shl, insert, off), mask))]
    case Op.iAddCarry, Op.iSubBorrow:
      let a = try word(o[0], i), b = try word(o[1], i)
      let t = f.type(a)
      let r = op2(i.op == Op.iAddCarry ? .iadd : .isub, a, b)
      let out = i.op == Op.iAddCarry ? icmp(ICmpPred.ult, r, a) : icmp(ICmpPred.ult, a, b)
      result = [r, sel(out, k(t, 1), k(t, 0))]
    case Op.uMulExtended, Op.sMulExtended:
      let a = try word(o[0], i), b = try word(o[1], i)
      let t = f.type(a)
      var hi = mulHigh(a, b)
      if i.op == Op.sMulExtended {
        hi = op2(.isub, hi, sel(icmp(ICmpPred.slt, a, k(t, 0)), b, k(t, 0)))
        hi = op2(.isub, hi, sel(icmp(ICmpPred.slt, b, k(t, 0)), a, k(t, 0)))
      }
      result = [op2(.imul, a, b), hi]
    case Op.quantizeToF16:
      let x = try word(o[0], i, float: true)
      let t = f.type(x)
      let q = emit(.fpext, t, [emit(.fptrunc, t.with(.f16), [x])])
      let tiny = emit(.fcmp, t.with(.bool), [emit(.fabs, t, [x]), fc(t, 1.0 / 16384)], imm: FCmpPred.olt)
      result = [sel(tiny, signedZero(x), q)]
    default:  // OpFRem, OpFMod
      let x = try word(o[0], i, float: true), y = try word(o[1], i, float: true)
      result = [remainder(x, y, i.op == Op.fMod ? .ffloor : .ftrunc)]
    }
    lv[Int(i.result)] = result
  }

  private mutating func signedZero(_ x: ValueID) -> ValueID { cast(andk(cast(x, .i32), 0x8000_0000), .f32) }

  /// 2^e as a float, for e in [-126, 127].
  private mutating func powerOfTwo(_ e: ValueID) -> ValueID { cast(shl(op2(.iadd, e, k(f.type(e), 127)), 23), .f32) }

  private mutating func clampExponent(_ e: ValueID) -> ValueID {
    let t = f.type(e)
    return op2(.smin, op2(.smax, e, k(t, UInt32(bitPattern: -126))), k(t, 127))
  }

  /// The GLSL.std.450 decomposition, bit-search and pack instructions: their operand and result types differ.
  mutating func lowerBitExt(_ n: Int, _ i: SPIRVInstruction) throws(CompileError) {
    let o = Array(i.operands[2...])
    let need = n == 35 || n == 51 || n == 53 ? 2 : 1
    guard o.count == need else { throw fail(i, "GLSL.std.450 \(glslNames[n]) takes \(need) operands") }
    let result: [ValueID]
    switch n {
    case 35, 36:  // Modf, ModfStruct
      let x = try word(o[0], i, float: true)
      let t = f.type(x)
      let whole = emit(.ftrunc, t, [x])
      let inf = emit(.fcmp, t.with(.bool), [emit(.fabs, t, [x]), fc(t, .infinity)], imm: FCmpPred.oeq)
      // Both results take x's sign, a zero one too.
      let part = sel(inf, signedZero(x), op2(.fsub, x, whole))
      let frac = cast(op2(.or, cast(part, .i32), cast(signedZero(x), .i32)), .f32)
      if n == 35 {
        try storeThrough(o[1], whole, i)
        result = [frac]
      } else {
        result = [frac, whole]
      }
    case 51, 52:  // Frexp, FrexpStruct
      let x = try word(o[0], i, float: true)
      let t = f.type(x), ti = t.with(.i32)
      let field = andk(shr(cast(x, .i32), 23), 0xff)
      let small = icmp(ICmpPred.eq, field, k(ti, 0))
      let y = sel(small, op2(.fmul, x, fc(t, 16_777_216)), x)
      let bits = cast(y, .i32)
      let zero = emit(.fcmp, t.with(.bool), [emit(.fabs, t, [y]), fc(t, 0)], imm: FCmpPred.oeq)
      let biased = op2(.isub, andk(shr(bits, 23), 0xff), sel(small, k(ti, 150), k(ti, 126)))
      let exp = sel(zero, k(ti, 0), biased)
      let half = cast(op2(.or, andk(bits, 0x807f_ffff), k(ti, 0x3f00_0000)), .f32)
      let man = sel(zero, x, half)
      if n == 51 {
        try storeThrough(o[1], exp, i)
        result = [man]
      } else {
        result = [man, exp]
      }
    case 53:  // Ldexp
      let x = try word(o[0], i, float: true)
      let e = try word(o[1], i)
      let ti = f.type(e)
      guard ti.lanes == f.type(x).lanes else { throw fail(i, "the operands' widths differ") }
      let all = op2(.smin, op2(.smax, e, k(ti, UInt32(bitPattern: -300))), k(ti, 300))
      let first = clampExponent(all)
      let rest = op2(.isub, all, first)
      let second = clampExponent(rest)
      let third = clampExponent(op2(.isub, rest, second))
      var r = op2(.fmul, x, powerOfTwo(first))
      r = op2(.fmul, r, powerOfTwo(second))
      result = [op2(.fmul, r, powerOfTwo(third))]
    case 54...57:  // PackSnorm4x8, PackUnorm4x8, PackSnorm2x16, PackUnorm2x16
      let signed = n == 54 || n == 56
      let width: UInt32 = n < 56 ? 8 : 16
      let count = Int(32 / width)
      let x = try word(o[0], i, float: true)
      let t = f.type(x)
      guard t.lanes == count else { throw fail(i, "the operand is not a vector of \(count) floats") }
      let scale = Double((1 << (width - (signed ? 1 : 0))) - 1)
      let clamped = op2(.fmin, op2(.fmax, x, fc(t, signed ? -1 : 0)), fc(t, 1))
      let rounded = emit(.fround, t, [op2(.fmul, clamped, fc(t, scale))])
      let ints = emit(signed ? .fptosi : .fptoui, t.with(.i32), [rounded])
      let l = lanes(andk(ints, (1 << width) - 1))
      var acc = l[0]
      for j in 1..<count { acc = op2(.or, acc, shl(l[j], width * UInt32(j))) }
      result = [acc]
    case 58:  // PackHalf2x16
      let x = try word(o[0], i, float: true)
      guard f.type(x).lanes == 2 else { throw fail(i, "the operand is not a vector of 2 floats") }
      let l = lanes(emit(.fptrunc, .vector(.f16, 2), [x]))
      let low = emit(.zext, .i32, [cast(l[0], .i16)])
      let high = emit(.zext, .i32, [cast(l[1], .i16)])
      result = [op2(.or, low, shl(high, 16))]
    case 59:  // PackDouble2x32
      let v = try val(o[0], i)
      guard f.type(v) == .vector(.i32, 2) else { throw fail(i, "the operand is not a vector of 2 integers") }
      result = [emit(.bitcast, .scalar(.f64), [v])]
    case 65:  // UnpackDouble2x32
      let v = try val(o[0], i)
      guard f.type(v) == .scalar(.f64) else { throw fail(i, "the operand is not a double") }
      result = [emit(.bitcast, .vector(.i32, 2), [v])]
    case 60, 61, 63, 64:  // UnpackSnorm2x16, UnpackUnorm2x16, UnpackSnorm4x8, UnpackUnorm4x8
      let signed = n == 60 || n == 63
      let width: UInt32 = n < 63 ? 16 : 8
      let u = try word(o[0], i)
      let scale = Double((1 << (width - (signed ? 1 : 0))) - 1)
      var out: [ValueID] = []
      for j in 0..<(32 / width) {
        if signed {
          let part = op2(.ashr, shl(u, 32 - width * (j + 1)), k(.i32, 32 - width))
          let q = op2(.fdiv, emit(.sitofp, .f32, [part]), fc(.f32, scale))
          out.append(op2(.fmax, q, fc(.f32, -1)))
        } else {
          let part = andk(shr(u, width * j), (1 << width) - 1)
          out.append(op2(.fdiv, emit(.uitofp, .f32, [part]), fc(.f32, scale)))
        }
      }
      result = [makeVector(out)]
    case 62:  // UnpackHalf2x16
      let u = try word(o[0], i)
      var out: [ValueID] = []
      for j in 0..<UInt32(2) {
        let half = cast(emit(.trunc, .scalar(.i16), [shr(u, 16 * j)]), .f16)
        out.append(emit(.fpext, .f32, [half]))
      }
      result = [makeVector(out)]
    default:  // FindILsb, FindSMsb, FindUMsb
      let x = try word(o[0], i)
      let t = f.type(x)
      if n == 73 {
        let below = op2(.isub, op2(.and, x, emit(.ineg, t, [x])), k(t, 1))
        result = [sel(icmp(ICmpPred.eq, x, k(t, 0)), k(t, .max), bitCount(below))]
      } else if n == 74 {
        result = [findUMsb(op2(.xor, x, op2(.ashr, x, k(t, 31))))]
      } else {
        result = [findUMsb(x)]
      }
    }
    lv[Int(i.result)] = result
  }
}
