// SPDX-License-Identifier: BSD-3-Clause

// The bit, extended-arithmetic, float-decomposition and pack instructions in one compute shader, and what each gives: the
// compiler's tests run it on the IR and the backend's on the compiled Mali code.

/// The shader reads x and y from words 0 and 1 of the buffer at (0, 0) and writes each instruction's result after them.
public enum BitCorpus {
  /// Words chosen at the edges: zero, signs, the ends of the ranges, and floats' zero, signs, a denormal, infinity and ties.
  public static let inputs: [(UInt32, UInt32)] = [
    (0, 0), (1, 1), (0xffff_ffff, 0xffff_ffff), (0x8000_0000, 1), (0x7fff_ffff, 0x8000_0000), (0x0001_0000, 0x0000_2004),
    (0x1234_5678, 0x9abc_def0), (0xdead_beef, 0x0000_2000),
    (Float(5.5).bitPattern, Float(-2).bitPattern), (Float(-5.5).bitPattern, Float(2).bitPattern),
    (Float(-0.0).bitPattern, Float(3).bitPattern), (Float(0.5).bitPattern, Float(-0.25).bitPattern),
    (0x0000_0001, Float(1).bitPattern), (Float.infinity.bitPattern, Float(2).bitPattern), (Float(3).bitPattern, 130),
    (Float(1).bitPattern, UInt32(bitPattern: -140)), (Float(1e-7).bitPattern, Float(1000).bitPattern),
    (Float(-2).bitPattern, Float(-7.25).bitPattern), (0x3f80_1000, 0x3f80_3000), (Float(65520).bitPattern, Float(65504).bitPattern),
    (Float.nan.bitPattern, Float(-65520).bitPattern), (0x7c00_fc00, 0x3c00_c000),
  ]

  private struct Case {
    var name: String
    var body: String
    /// nil: this input's result is left open.
    var expect: (UInt32, UInt32) -> UInt32?
  }

  private static func field(_ y: UInt32) -> (offset: UInt32, count: UInt32) {
    let offset = y & 31
    return (offset, min((y >> 8) & 63, 32 - offset))
  }

  private static func mask(_ count: UInt32) -> UInt32 { count >= 32 ? ~0 : (1 << count) - 1 }

  private static func fl(_ x: UInt32) -> Float { Float(bitPattern: x) }

  /// A float result whose NaNs are left open.
  private static func result(_ v: Float) -> UInt32? { v.isNaN ? nil : v.bitPattern }

  private static func msb(_ x: UInt32) -> UInt32 { x == 0 ? ~0 : UInt32(31 - x.leadingZeroBitCount) }

  /// A finite, nonzero-or-zero float the remainders are defined for.
  private static func divisible(_ x: UInt32, _ y: UInt32) -> (Float, Float)? {
    let a = fl(x), b = fl(y)
    guard a.isFinite, b.isFinite, b != 0, (a == 0 || a.isNormal), b.isNormal, abs(a / b) < 1e6 else { return nil }
    return (a, b)
  }

  private static var cases: [Case] {
    func one(_ name: String, _ body: String, _ e: @escaping (UInt32, UInt32) -> UInt32?) -> Case {
      Case(name: name, body: body, expect: e)
    }
    func ext(_ name: String, _ type: String, _ number: Int, _ args: String, _ e: @escaping (UInt32, UInt32) -> UInt32?) -> Case {
      one(name, "%r%n = OpExtInst \(type) %glsl \(number) \(args)", e)
    }
    func pair(_ name: String, _ op: String, _ member: Int, _ e: @escaping (UInt32, UInt32) -> UInt32?) -> Case {
      one(name, "%p%n = \(op) %pair %x %y\n%r%n = OpCompositeExtract %uint %p%n \(member)", e)
    }
    var c: [Case] = [
      one("BitCount", "%r%n = OpBitCount %uint %x") { x, _ in UInt32(x.nonzeroBitCount) },
      one("BitReverse", "%r%n = OpBitReverse %uint %x") { x, _ in (0..<32).reduce(0) { $0 << 1 | (x >> $1) & 1 } },
      ext("FindILsb", "%uint", 73, "%x") { x, _ in x == 0 ? ~0 : UInt32(x.trailingZeroBitCount) },
      ext("FindSMsb", "%uint", 74, "%x") { x, _ in msb(x & 0x8000_0000 != 0 ? ~x : x) },
      ext("FindUMsb", "%uint", 75, "%x") { x, _ in msb(x) },
      one("BitFieldUExtract", "%r%n = OpBitFieldUExtract %uint %x %off %cnt") { x, y in
        let f = field(y)
        return f.count == 0 ? 0 : (x >> f.offset) & mask(f.count)
      },
      one("BitFieldSExtract", "%r%n = OpBitFieldSExtract %uint %x %off %cnt") { x, y in
        let f = field(y)
        if f.count == 0 { return 0 }
        return UInt32(bitPattern: Int32(bitPattern: x << (32 - f.offset - f.count)) >> Int32(32 - f.count))
      },
      one("BitFieldInsert", "%r%n = OpBitFieldInsert %uint %x %y %off %cnt") { x, y in
        let f = field(y)
        let m = mask(f.count) << f.offset
        return x & ~m | (y << f.offset) & m
      },
      pair("IAddCarry sum", "OpIAddCarry", 0) { x, y in x &+ y },
      pair("IAddCarry carry", "OpIAddCarry", 1) { x, y in x.addingReportingOverflow(y).overflow ? 1 : 0 },
      pair("ISubBorrow difference", "OpISubBorrow", 0) { x, y in x &- y },
      pair("ISubBorrow borrow", "OpISubBorrow", 1) { x, y in x < y ? 1 : 0 },
      pair("UMulExtended low", "OpUMulExtended", 0) { x, y in x &* y },
      pair("UMulExtended high", "OpUMulExtended", 1) { x, y in x.multipliedFullWidth(by: y).high },
      pair("SMulExtended high", "OpSMulExtended", 1) { x, y in
        UInt32(bitPattern: Int32(bitPattern: x).multipliedFullWidth(by: Int32(bitPattern: y)).high)
      },
      one("FRem", "%r%n = OpFRem %float %fx %fy\n") { x, y in
        divisible(x, y).map { a, b in a.addingProduct(-(a / b).rounded(.towardZero), b).bitPattern }
      },
      one("FMod", "%r%n = OpFMod %float %fx %fy") { x, y in
        divisible(x, y).map { a, b in a.addingProduct(-(a / b).rounded(.down), b).bitPattern }
      },
      ext("Modf fraction", "%float", 35, "%fx %whole") { x, _ in
        let a = fl(x)
        if a.isNaN { return nil }
        if a.isInfinite { return x & 0x8000_0000 }
        return (a - a.rounded(.towardZero)).bitPattern | x & 0x8000_0000
      },
      one("Modf whole", "%r%n = OpLoad %float %whole") { x, _ in result(fl(x).rounded(.towardZero)) },
      ext("Frexp significand", "%float", 51, "%fx %expo") { x, _ in
        let a = fl(x)
        if !a.isFinite { return nil }
        return a == 0 ? x : Float(sign: a.sign, exponent: -1, significand: a.significand).bitPattern
      },
      one("Frexp exponent", "%e%n = OpLoad %int %expo\n%r%n = OpBitcast %uint %e%n") { x, _ in
        let a = fl(x)
        if !a.isFinite { return nil }
        return a == 0 ? 0 : UInt32(bitPattern: Int32(a.exponent) + 1)
      },
      ext("Ldexp", "%float", 53, "%fx %sy") { x, y in
        let a = fl(x), e = Int32(bitPattern: y)
        if a.isNaN { return nil }
        return Float(Double(a) * pow2(Int(max(-400, min(400, e))))).bitPattern
      },
      one("QuantizeToF16", "%r%n = OpQuantizeToF16 %float %fx") { x, _ in
        let a = fl(x)
        if a.isNaN { return nil }
        if abs(a) < 0x1p-14 { return x & 0x8000_0000 }
        return (quantized(a)).bitPattern
      },
    ]
    // The packs of (x, y, x, y) as floats, and the unpacks of x.
    for (name, number, signed, width) in [("PackSnorm4x8", 54, true, 8), ("PackUnorm4x8", 55, false, 8)] {
      c.append(ext(name, "%uint", number, "%xyxy") { x, y in
        let p = packed(x, signed, width) | packed(y, signed, width) << UInt32(width)
        return p | p << 16
      })
    }
    for (name, number, signed) in [("PackSnorm2x16", 56, true), ("PackUnorm2x16", 57, false)] {
      c.append(ext(name, "%uint", number, "%xy") { x, y in packed(x, signed, 16) | packed(y, signed, 16) << 16 })
    }
    c.append(ext("PackHalf2x16", "%uint", 58, "%xy") { x, y in
      guard let low = half(x), let high = half(y) else { return nil }
      return low | high << 16
    })
    for k in 0..<2 {
      c.append(one("UnpackHalf2x16 \(k)", "%up%n = OpExtInst %v2float %glsl 62 %x\n%r%n = OpCompositeExtract %float %up%n \(k)") { x, _ in
        unhalf(x >> UInt32(16 * k) & 0xffff)
      })
    }
    c.append(ext("PackHalf2x16 of constants", "%uint", 58, "%small") { _, _ in
      // %small is (0.5, -2): exact halves.
      0xc000_3800
    })
    for (name, type, number, signed, width, count) in [
      ("UnpackSnorm2x16", "%v2float", 60, true, 16, 2), ("UnpackUnorm2x16", "%v2float", 61, false, 16, 2),
      ("UnpackSnorm4x8", "%v4float", 63, true, 8, 4), ("UnpackUnorm4x8", "%v4float", 64, false, 8, 4),
    ] {
      for k in 0..<count {
        c.append(one("\(name) \(k)", "%up%n = OpExtInst \(type) %glsl \(number) %x\n%r%n = OpCompositeExtract %float %up%n \(k)") { x, _ in
          let part = (x >> UInt32(width * k)) & mask(UInt32(width))
          if !signed { return (Float(part) / Float(mask(UInt32(width)))).bitPattern }
          let s = Int32(bitPattern: part << UInt32(32 - width)) >> Int32(32 - width)
          return max(Float(s) / Float(mask(UInt32(width - 1))), -1).bitPattern
        })
      }
    }
    return c
  }

  /// A float's half, ties to even; nil where it is left open (a NaN, and what a half can only hold as a denormal).
  private static func half(_ x: UInt32) -> UInt32? {
    let a = fl(x), sign = x >> 16 & 0x8000
    if a.isNaN { return nil }
    if a == 0 { return sign }
    if abs(a) >= 65520 { return sign | 0x7c00 }
    if abs(a) < 0x1p-14 { return nil }
    var h = ((x >> 23 & 0xff) - 112) << 10 | (x >> 13 & 0x3ff)
    let rest = x & 0x1fff
    if rest > 0x1000 || (rest == 0x1000 && h & 1 == 1) { h += 1 }
    return sign | h
  }

  /// A half's float, as bits; nil for a NaN or a denormal.
  private static func unhalf(_ h: UInt32) -> UInt32? {
    let sign = (h & 0x8000) << 16, exponent = h >> 10 & 0x1f, man = h & 0x3ff
    if exponent == 0 { return man == 0 ? sign : nil }
    if exponent == 31 { return man == 0 ? sign | 0x7f80_0000 : nil }
    return sign | (exponent + 112) << 23 | man << 13
  }

  private static func pow2(_ e: Int) -> Double { Double(sign: .plus, exponent: e, significand: 1) }

  /// A float rounded to a half's 11 significant bits (ties to even), or infinity past the half's range.
  private static func quantized(_ a: Float) -> Float {
    if abs(a) >= 65520 { return a < 0 ? -.infinity : .infinity }
    let unit = Float(sign: .plus, exponent: a.exponent - 10, significand: 1)
    return (a / unit).rounded(.toNearestOrEven) * unit
  }

  private static func packed(_ x: UInt32, _ signed: Bool, _ width: Int) -> UInt32 {
    let a = fl(x)
    let low: Float = signed ? -1 : 0
    let clamped = a.isNaN ? low : min(max(a, low), 1)
    let scale = Float((1 << (width - (signed ? 1 : 0))) - 1)
    return UInt32(bitPattern: Int32((clamped * scale).rounded(.toNearestOrEven))) & mask(UInt32(width))
  }

  public static var names: [String] { cases.map(\.name) }

  /// The words after x and y the shader writes, nil where the result is open.
  public static func expected(_ x: UInt32, _ y: UInt32) -> [UInt32?] { cases.map { $0.expect(x, y) } }

  public static var text: String {
    var body = ""
    for (n, c) in cases.enumerated() {
      body += c.body.replacingOccurrences(of: "%n", with: "\(n)") + "\n"
      let float = c.body.contains("= OpFRem") || c.body.contains("= OpFMod") || c.body.contains("%float")
        && !c.body.contains("OpBitcast %uint")
      if float {
        body += "%w\(n) = OpBitcast %uint %r\(n)\n"
      }
      body += "%o\(n) = OpAccessChain %ptr_sb_uint %buf %u0 %k\(n)\nOpStore %o\(n) %\(float ? "w" : "r")\(n)\n"
    }
    let constants = cases.indices.map { "%k\($0) = OpConstant %uint \($0 + 2)" }.joined(separator: "\n")
    return """
      OpCapability Shader
      %glsl = OpExtInstImport "GLSL.std.450"
      OpMemoryModel Logical GLSL450
      OpEntryPoint GLCompute %main "main"
      OpExecutionMode %main LocalSize 1 1 1
      OpDecorate %uarr ArrayStride 4
      OpMemberDecorate %B 0 Offset 0
      OpDecorate %B Block
      OpDecorate %buf DescriptorSet 0
      OpDecorate %buf Binding 0
      \(Corpus.prelude)
      %v2float = OpTypeVector %float 2
      %ptr_fn_float = OpTypePointer Function %float
      %ptr_fn_int = OpTypePointer Function %int
      %pair = OpTypeStruct %uint %uint
      %half = OpConstant %float 0.5f
      %minus2 = OpConstant %float -2.0f
      %small = OpConstantComposite %v2float %half %minus2
      %uarr = OpTypeRuntimeArray %uint
      %B = OpTypeStruct %uarr
      %ptr_sb_B = OpTypePointer StorageBuffer %B
      %buf = OpVariable %ptr_sb_B StorageBuffer
      \(constants)
      %u8 = OpConstant %uint 8
      %u31 = OpConstant %uint 31
      %u63 = OpConstant %uint 63
      %main = OpFunction %void None %fn
      %entry = OpLabel
      %whole = OpVariable %ptr_fn_float Function
      %expo = OpVariable %ptr_fn_int Function
      %px = OpAccessChain %ptr_sb_uint %buf %u0 %u0
      %x = OpLoad %uint %px
      %py = OpAccessChain %ptr_sb_uint %buf %u0 %u1
      %y = OpLoad %uint %py
      %fx = OpBitcast %float %x
      %fy = OpBitcast %float %y
      %sy = OpBitcast %int %y
      %xy = OpCompositeConstruct %v2float %fx %fy
      %xyxy = OpCompositeConstruct %v4float %fx %fy %fx %fy
      %off = OpBitwiseAnd %uint %y %u31
      %high = OpShiftRightLogical %uint %y %u8
      %want = OpBitwiseAnd %uint %high %u63
      %room = OpISub %uint %u32 %off
      %over = OpUGreaterThan %bool %want %room
      %cnt = OpSelect %uint %over %room %want
      \(body)OpReturn
      OpFunctionEnd
      """
  }
}
