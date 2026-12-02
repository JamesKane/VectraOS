// SPDX-License-Identifier: BSD-3-Clause

// Vertex input: each Input variable with a Location becomes a Private variable that the entry function fills, before
// anything else runs, from its attribute's words in the vertex buffer: `vertexBuffer[binding] + index * stride +
// offset`, `index` being VertexIndex (InstanceIndex for a per-instance binding), converted from the attribute's format.

/// What an attribute's format delivers: 0 float, 1 unsigned, 2 signed integer components.
private func numeric(_ f: VertexFormat) -> (kind: Int, components: Int, byteMode: ByteMode?) {
  switch f {
  case .byteComponents(let n, let mode): return (mode == .uint ? 1 : mode == .sint ? 2 : 0, n, mode)
  case .r32Float: return (0, 1, nil)
  case .rg32Float: return (0, 2, nil)
  case .rgb32Float: return (0, 3, nil)
  case .rgba32Float: return (0, 4, nil)
  case .r32Uint: return (1, 1, nil)
  case .rg32Uint: return (1, 2, nil)
  case .rgb32Uint: return (1, 3, nil)
  case .rgba32Uint: return (1, 4, nil)
  case .r32Sint: return (2, 1, nil)
  case .rg32Sint: return (2, 2, nil)
  case .rgb32Sint: return (2, 3, nil)
  case .rgba32Sint: return (2, 4, nil)
  case .rgba8Unorm: return (0, 4, .unorm)
  case .rg8Unorm: return (0, 2, .unorm)
  case .r8Unorm: return (0, 1, .unorm)
  }
}

extension Rewriter {
  /// `bytes` (1 to 4) bytes from the 64-bit address `address`, which may be any, as the low bytes of a word: each byte is
  /// taken from the aligned word that holds it, so nothing past the bytes asked for is read.
  mutating func loadUnalignedWord(at address: UInt32, bytes: Int) -> UInt32 {
    var word: UInt32 = 0
    for j in 0..<bytes {
      let a = j == 0 ? address : offset(address, by: UInt64(j), pre: true)
      let aligned = emit(SPV.opBitwiseAnd, ulongType(), [a, ulong(0xFFFF_FFFF_FFFF_FFFC)], pre: true)
      let w = loadWord(at: aligned, pre: true)
      let low = emit(SPV.opUConvert, uintType(), [a], pre: true)
      let bit = emit(SPV.opBitwiseAnd, uintType(), [low, uint(3)], pre: true)
      let shift = emit(SPV.opIMul, uintType(), [bit, uint(8)], pre: true)
      let moved = emit(SPV.opShiftRightLogical, uintType(), [w, shift], pre: true)
      var byte = emit(SPV.opBitwiseAnd, uintType(), [moved, uint(255)], pre: true)
      if j > 0 { byte = emit(SPV.opShiftLeftLogical, uintType(), [byte, uint(UInt64(8 * j))], pre: true) }
      word = j == 0 ? byte : emit(SPV.opBitwiseOr, uintType(), [word, byte], pre: true)
    }
    return word
  }

  /// What the variable's type is: the element (float, int or uint) and the component count.
  func inputShape(_ v: VarInfo) throws(LoweringError) -> (element: UInt32, kind: Int, count: Int) {
    var element = v.leaf
    var count = 1
    switch typeOf(v.leaf) {
    case .vector(let e, let n)?:
      element = e
      count = n
    case .matrix?: throw .unsupported("a matrix vertex input")
    case .array?, .runtimeArray?: throw .unsupported("an array vertex input")
    case .structure?: throw .unsupported("a structure vertex input")
    default: break
    }
    switch typeOf(element) {
    case .float(let w)?:
      guard w == 32 else { throw .unsupported("a vertex input of \(w)-bit type") }
      return (element, 0, count)
    case .int(let w, let signed)?:
      guard w == 32 else { throw .unsupported("a vertex input of \(w)-bit type") }
      return (element, signed ? 2 : 1, count)
    default: throw .unsupported("a vertex input that is not a 32-bit float or integer")
    }
  }

  func checkVertexInput(_ v: VarInfo) throws(LoweringError) {
    let shape = try inputShape(v)
    var attribute: VertexAttribute? = nil
    for a in layout.vertexAttributes where a.location == v.location { attribute = a }
    guard let a = attribute else { throw .invalid("the vertex input at location \(v.location) has no attribute") }
    var binding: VertexBinding? = nil
    for b in layout.vertexBindings where b.binding == a.binding { binding = b }
    guard let b = binding else { throw .invalid("the attribute at location \(v.location) names binding \(a.binding), which the layout doesn't have") }
    guard b.binding < UInt32(RootBlock.maxVertexInputBindings) else {
      throw .invalid("vertex binding \(b.binding) is over the \(RootBlock.maxVertexInputBindings) the root block holds")
    }
    let (kind, _, _) = numeric(a.format)
    if (kind == 0) != (shape.kind == 0) {
      throw .invalid("the vertex input at location \(v.location) is \(shape.kind == 0 ? "a float" : "an integer") and its attribute is not")
    }
  }

  /// A vertex or instance index as a uint, loaded from the built-in (declared if the program has none).
  mutating func indexBuiltin(_ builtin: UInt32) -> UInt32 {
    var found = -1
    for (n, b) in builtinVars.enumerated() where b.builtin == builtin { found = n }
    if found < 0 {
      for g in m.globals where g.op == SPV.opVariable && g.w.count >= 3 && g.w[2] == SPV.input && check(g.w[1]) {
        if decoration(g.w[1], SPV.decBuiltIn) == builtin, case .pointer(_, let pointee)? = typeOf(g.w[0]) {
          var signed = false
          if case .int(_, let s)? = typeOf(pointee) { signed = s }
          builtinVars.append((builtin: builtin, variable: g.w[1], signed: signed))
          found = builtinVars.count - 1
        }
      }
    }
    if found < 0 {
      let id = newVariable(pointerType(SPV.input, uintType()), storage: SPV.input)
      decorate(id, SPV.decBuiltIn, [builtin])
      extraInterface.append((id: id, isInput: true))
      builtinVars.append((builtin: builtin, variable: id, signed: false))
      found = builtinVars.count - 1
    }
    let b = builtinVars[found]
    let type = b.signed ? intType() : uintType()
    let value = emit(SPV.opLoad, type, [b.variable], pre: true)
    return b.signed ? emit(SPV.opBitcast, uintType(), [value], pre: true) : value
  }

  /// The entry function's start for a vertex shader: every used input fetched and stored.
  mutating func vertexPrologue() throws(LoweringError) {
    for vi in vars.indices where vars[vi].kind == .vertexInput && vars[vi].used {
      let v = vars[vi]
      let shape = try inputShape(v)
      var attribute: VertexAttribute? = nil
      for a in layout.vertexAttributes where a.location == v.location { attribute = a }
      var binding: VertexBinding? = nil
      for b in layout.vertexBindings where b.binding == attribute?.binding { binding = b }
      guard let a = attribute, let b = binding else { throw .invalid("the vertex input at location \(v.location) has no attribute") }

      // Where it is.
      var index: UInt32
      if b.perInstance {
        if fnInstanceIndex == 0 { fnInstanceIndex = indexBuiltin(SPV.builtInInstanceIndex) }
        index = fnInstanceIndex
      } else {
        if fnVertexIndex == 0 { fnVertexIndex = indexBuiltin(SPV.builtInVertexIndex) }
        index = fnVertexIndex
      }
      var address = vertexBufferAddress(Int(b.binding))
      if b.dynamicStride {
        let wide = emit(SPV.opUConvert, ulongType(), [index], pre: true)
        let scaled = emit(SPV.opIMul, ulongType(), [wide, vertexStride(Int(b.binding))], pre: true)
        address = emit(SPV.opIAdd, ulongType(), [address, scaled], pre: true)
      } else if b.stride != 0 {
        let wide = emit(SPV.opUConvert, ulongType(), [index], pre: true)
        let scaled = b.stride == 1 ? wide : emit(SPV.opIMul, ulongType(), [wide, ulong(UInt64(b.stride))], pre: true)
        address = emit(SPV.opIAdd, ulongType(), [address, scaled], pre: true)
      }
      address = offset(address, by: UInt64(a.offset), pre: true)
      if layout.robustBuffers {
        // The attribute's bytes must lie in the vertex buffer's: the fetch's end, from the buffer's address, is at most
        // its range. Otherwise the fetch reads the scratch memory's zeros.
        let start = emit(SPV.opISub, ulongType(), [address, vertexBufferAddress(Int(b.binding))], pre: true)
        let end = offset(start, by: UInt64(a.format.bytes), pre: true)
        let inside = emit(SPV.opULessThanEqual, boolType(), [end, vertexBufferRange(Int(b.binding))], pre: true)
        address = emit(SPV.opSelect, ulongType(), [inside, address, scratchAddress()], pre: true)
      }

      // Its words.
      let (kind, available, byteMode) = numeric(a.format)
      let unorm = byteMode != nil
      let words = unorm ? 1 : available
      // A word at an address that isn't a multiple of 4, and the formats of fewer than four bytes, are read a byte at a time.
      let bytewise = a.offset % 4 != 0 || b.stride % 4 != 0 || b.dynamicStride || (unorm && available < 4)
      var raw: [UInt32] = []
      for k in 0..<words {
        let at = offset(address, by: UInt64(4 * k), pre: true)
        if bytewise {
          raw.append(loadUnalignedWord(at: at, bytes: unorm ? available : 4))
        } else {
          raw.append(loadWord(at: at, pre: true))
        }
      }

      // Its components, as the program's type.
      var components: [UInt32] = []
      let uintT = uintType()
      for k in 0..<shape.count {
        if k < available {
          if let mode = byteMode {
            var byte = raw[0]
            let signed = mode == .snorm || mode == .sscaled || mode == .sint
            if signed {
              // Sign-extended: the byte moved to the top, then back down.
              if k < 3 { byte = emit(SPV.opShiftLeftLogical, uintT, [byte, uint(UInt64(24 - 8 * k))], pre: true) }
              byte = emit(SPV.opShiftRightArithmetic, uintT, [byte, uint(24)], pre: true)
            } else {
              if k > 0 { byte = emit(SPV.opShiftRightLogical, uintT, [byte, uint(UInt64(8 * k))], pre: true) }
              if k < 3 { byte = emit(SPV.opBitwiseAnd, uintT, [byte, uint(255)], pre: true) }
            }
            if mode == .uint || mode == .sint {
              components.append(shape.kind == 2 ? emit(SPV.opBitcast, shape.element, [byte], pre: true) : byte)
            } else {
              var f = emit(signed ? SPV.opConvertSToF : SPV.opConvertUToF, floatType(), [byte], pre: true)
              if mode == .unorm {
                f = emit(SPV.opFDiv, floatType(), [f, findConstant(floatType(), UInt64(Float(255).bitPattern))], pre: true)
              } else if mode == .snorm {
                f = emit(SPV.opFDiv, floatType(), [f, findConstant(floatType(), UInt64(Float(127).bitPattern))], pre: true)
                // -128 is below -1, which the format clamps.
                let low = emit(SPV.opFOrdLessThan, boolType(), [f, findConstant(floatType(), UInt64(Float(-1).bitPattern))], pre: true)
                f = emit(SPV.opSelect, floatType(), [low, findConstant(floatType(), UInt64(Float(-1).bitPattern)), f], pre: true)
              }
              components.append(f)
            }
          } else if shape.kind == 0 {
            components.append(emit(SPV.opBitcast, floatType(), [raw[k]], pre: true))
          } else if shape.kind == 2 {
            components.append(emit(SPV.opBitcast, shape.element, [raw[k]], pre: true))
          } else {
            components.append(raw[k])
          }
        } else {
          // What Vulkan fills a missing component with: 0, and 1 for the fourth.
          let one = k == 3
          if shape.kind == 0 {
            components.append(findConstant(floatType(), one ? UInt64(Float(1).bitPattern) : 0))
          } else {
            components.append(findConstant(shape.element, one ? 1 : 0))
          }
        }
      }
      _ = kind
      let value = shape.count == 1 ? components[0] : emit(SPV.opCompositeConstruct, v.leaf, components, pre: true)
      pre.append(RawInst(SPV.opStore, [v.id, value]))
    }
  }
}
