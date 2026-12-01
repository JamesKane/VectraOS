// SPDX-License-Identifier: BSD-3-Clause

// SPIR-V's integer dot products (SPV_KHR_integer_dot_product: OpSDot, OpUDot, OpSUDot and their AccSat forms, the DotProduct
// capabilities) as plain integer arithmetic: each component pair is widened to the result's width (sign-extended for a signed
// operand, zero-extended for an unsigned one), multiplied, and the products are added in the result's width. The AccSat forms
// then add the accumulator with saturation (the sum is clamped to the result type's range, found from the carry or the overflow
// of the add). The hardware has no dot-product instruction the compiler uses, so none is accelerated: the device says so in
// VkPhysicalDeviceShaderIntegerDotProductProperties.
//
// An operand is a vector of 8, 16, 32 or 64-bit integers, or one 32-bit integer holding four 8-bit components
// (PackedVectorFormat4x8Bit), the first component in the low byte.

extension Lowerer {
  mutating func lowerIntegerDot(_ i: SPIRVInstruction) throws(CompileError) {
    let o = i.operands
    guard o.count >= 2 else { throw fail(i, "needs two vectors") }
    let r = try irType(i.type, i)
    guard case .scalar(let rs) = r, rs.isInt else { throw fail(i, "the result must be a scalar integer") }
    let saturating = i.op >= 4453
    // 4450 SDot, 4451 UDot, 4452 SUDot; 4453 to 4455 the same with an accumulator.
    let kind = Int(i.op) - (saturating ? 4453 : 4450)
    let signedA = kind != 1
    let signedB = kind == 0
    let a = try val(o[0], i)
    let b = try val(o[1], i)
    var acc: ValueID?
    if saturating {
      guard o.count >= 3 else { throw fail(i, "needs an accumulator") }
      acc = try val(o[2], i)
      try expect(acc!, r, o[2], i)
    }
    var la: [ValueID]
    var lb: [ValueID]
    if case .vector(let ea, let n) = f.type(a) {
      guard f.type(b) == f.type(a), ea.isInt, n >= 2 else { throw fail(i, "the vectors must be integer vectors of one type") }
      guard ea.bits <= rs.bits else { throw fail(i, "the result is narrower than the components") }
      la = lanes(a)
      lb = lanes(b)
    } else {
      // Four 8-bit components in one 32-bit word.
      guard f.type(a) == .i32, f.type(b) == .i32 else { throw fail(i, "a packed operand must be a 32-bit integer") }
      guard o.count == (saturating ? 4 : 3), o[saturating ? 3 : 2] == 0 else {
        throw fail(i, "the packed vector format must be PackedVectorFormat4x8Bit")
      }
      la = []
      lb = []
      for k in 0..<4 {
        la.append(extractByte(a, k, signed: signedA))
        lb.append(extractByte(b, k, signed: signedB))
      }
    }
    var sum: ValueID?
    for k in 0..<la.count {
      let x = widen(la[k], to: rs, signed: signedA)
      let y = widen(lb[k], to: rs, signed: signedB)
      let p = emit(.imul, r, [x, y])
      sum = sum.map { emit(.iadd, r, [$0, p]) } ?? p
    }
    guard let dot = sum else { throw fail(i, "no components") }
    guard let acc else {
      lv[Int(i.result)] = [dot]
      return
    }
    // The saturating add of the accumulator. The accumulator and the result are signed for the signed forms (SDotAccSat,
    // SUDotAccSat) and unsigned for the unsigned one.
    let total = emit(.iadd, r, [dot, acc])
    let bits = rs.bits
    if kind == 1 {
      // Unsigned: a sum below an addend wrapped.
      let wrapped = emit(.icmp, .bool, [total, acc], imm: ICmpPred.ult)
      let max = f.constant(rs, bits == 64 ? ~0 : (UInt64(1) << UInt64(bits)) - 1)
      lv[Int(i.result)] = [emit(.select, r, [wrapped, max, total])]
    } else {
      // Signed: the sum overflowed when both addends differ in sign from it; it clamps toward the dot's sign.
      let maxV = f.constant(rs, (UInt64(1) << UInt64(bits - 1)) - 1)
      let minV = f.constant(rs, UInt64(1) << UInt64(bits - 1))
      let zero = f.constant(rs, 0)
      let signDot = emit(.xor, r, [dot, total])
      let signAcc = emit(.xor, r, [acc, total])
      let overflow = emit(.icmp, .bool, [emit(.and, r, [signDot, signAcc]), zero], imm: ICmpPred.slt)
      let negative = emit(.icmp, .bool, [dot, zero], imm: ICmpPred.slt)
      let limit = emit(.select, r, [negative, minV, maxV])
      lv[Int(i.result)] = [emit(.select, r, [overflow, limit, total])]
    }
  }

  /// Byte `k` of a 32-bit word as a 32-bit integer, sign- or zero-extended.
  private mutating func extractByte(_ w: ValueID, _ k: Int, signed: Bool) -> ValueID {
    if signed {
      let up = emit(.shl, .i32, [w, cInt(.i32, 24 - 8 * k)])
      return emit(.ashr, .i32, [up, cInt(.i32, 24)])
    }
    let down = k == 0 ? w : emit(.lshr, .i32, [w, cInt(.i32, 8 * k)])
    return emit(.and, .i32, [down, cInt(.i32, 0xFF)])
  }

  /// `v` (a scalar integer) as the integer type `to`, extended by its sign or by zeros, or cut.
  private mutating func widen(_ v: ValueID, to: Scalar, signed: Bool) -> ValueID {
    guard case .scalar(let from) = f.type(v) else { return v }
    if from.bits == to.bits { return v }
    if from.bits > to.bits { return emit(.trunc, .scalar(to), [v]) }
    return emit(signed ? .sext : .zext, .scalar(to), [v])
  }
}
