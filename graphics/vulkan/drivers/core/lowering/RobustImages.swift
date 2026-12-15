// SPDX-License-Identifier: BSD-3-Clause

// Robust image access (robustImageAccess, Vulkan 1.3). With `LoweringLayout.robustImages`, a load from an image the
// hardware doesn't bound is checked here:
//
//   - OpImageFetch of a sampled image (1D or 2D, at a level) and of a texel buffer, and OpImageRead of a storage texel
//     buffer: the program's coordinates are compared with the image's size, queried as the program could query it
//     (OpImageQuerySizeLod, OpImageQuerySize), and its level with the image's levels; the fetch is made as the program
//     has it, and what it returns is zero in every channel where the access was outside.
//   - A storage image's own loads, stores and atomics are the hardware's: an out of bounds load reads (0, 0, 0, 1),
//     and a store or an atomic changes nothing (docs/boards/orangepi-6-plus, "What the G720 does where the spec was
//     silent"), and the Valhall backend guards the texel buffers' stores and atomics (PrepTexelBuffers).
//   - Sampling is the sampler's: its addressing modes decide what an outside coordinate reads.
//
// What the check costs, per fetch: the size and (for an image with levels) its level count, read from the descriptor,
// a compare a coordinate, and a select a channel. Without the flag, nothing is added.

extension Rewriter {
  /// The fetch or read, kept as the program has it with its result zeroed where the access is outside the image. False
  /// if the instruction is not one of these (it is then left for the ordinary rewrite).
  mutating func rewriteRobustImageLoad(_ inst: RawInst) throws(LoweringError) -> Bool {
    let w = inst.w
    guard w.count >= 4, check(w[0]), check(w[2]), check(w[3]) else { return false }
    guard case .image(_, let dim, _, let arrayed, let multisampled, _)? = typeOf(idType[Int(w[2])]) else { return false }
    // A storage image that is not a texel buffer is the hardware's.
    if inst.op == SPV.opImageRead && dim != 5 { return false }
    // A multisampled fetch has the sample as its one image operand, and is checked against the image's samples as well.
    if multisampled, dim != 1 || w.count != 6 || w[4] != SPV.imageOperandSample || !check(w[5]) {
      throw .unsupported("a multisampled image fetched with robust image access, but a 2D one by a sample alone")
    }
    guard dim == 0 || dim == 1 || dim == 2 || dim == 5, case .vector(let element, let channels)? = typeOf(w[0]) else { return false }
    // The coordinate's components: the dimensions (1D 1, 2D 2, 3D 3) and the layer of an arrayed image (a cube is not fetched).
    let components = dim == 5 ? 1 : Int(dim) + 1 + (arrayed ? 1 : 0)
    let image = w[2]
    usedImageQuery = true

    // The level, if the fetch has one.
    var lod: UInt32 = 0
    if dim != 5 && !multisampled {
      lod = uint(0)
      if w.count >= 6, w[4] & 2 != 0 { lod = w[5] }
    }
    let int = intType()
    let unsigned = uintType()
    let sizeType = components == 1 ? int : findType(SPV.opTypeVector, [int, UInt32(components)])
    let size: UInt32
    if dim == 5 || multisampled {
      size = emit(SPV.opImageQuerySize, sizeType, [image], pre: false)
    } else {
      size = emit(SPV.opImageQuerySizeLod, sizeType, [image, lod], pre: false)
    }
    var queried = [size]
    var levels: UInt32 = 0
    if dim != 5 && !multisampled {
      levels = emit(SPV.opImageQueryLevels, int, [image], pre: false)
      queried.append(levels)
    }
    var samples: UInt32 = 0
    if multisampled {
      samples = emit(SPV.opImageQuerySamples, int, [image], pre: false)
      queried.append(samples)
    }
    if nonUniform[Int(image)] { for q in queried { markNonUniform(q) } }

    // Each component of the coordinate, as an unsigned, under the size's (a negative one is huge).
    let coordinate = w[3]
    let coordinateType = idType[Int(coordinate)]
    var coordinateElement = coordinateType
    if case .vector(let e, _)? = typeOf(coordinateType) { coordinateElement = e }
    // The fetch's offset (ConstOffset or Offset, after the level), which the coordinate checked takes too: the layer has none.
    var moved: UInt32 = 0
    if w.count >= 5 && w[4] & 0x18 != 0 {
      let at = w[4] & 2 != 0 ? 6 : 5
      if at < w.count && check(w[at]) { moved = w[at] }
    }
    let moves = components - (arrayed ? 1 : 0)
    var inside: UInt32 = 0
    for k in 0..<components {
      var c = components == 1 ? coordinate : emit(SPV.opCompositeExtract, coordinateElement, [coordinate, UInt32(k)], pre: false)
      if moved != 0 && k < moves {
        var type = idType[Int(moved)]
        if case .vector(let e, _)? = typeOf(type) { type = e }
        let by = moves == 1 ? moved : emit(SPV.opCompositeExtract, type, [moved, UInt32(k)], pre: false)
        c = emit(SPV.opIAdd, coordinateElement, [c, by], pre: false)
      }
      let s = components == 1 ? size : emit(SPV.opCompositeExtract, int, [size, UInt32(k)], pre: false)
      let cu = emit(SPV.opBitcast, unsigned, [c], pre: false)
      let su = emit(SPV.opBitcast, unsigned, [s], pre: false)
      let below = emit(SPV.opULessThan, boolType(), [cu, su], pre: false)
      inside = inside == 0 ? below : emit(SPV.opLogicalAnd, boolType(), [inside, below], pre: false)
    }
    if multisampled {
      let sample = emit(SPV.opBitcast, unsigned, [w[5]], pre: false)
      let count = emit(SPV.opBitcast, unsigned, [samples], pre: false)
      let below = emit(SPV.opULessThan, boolType(), [sample, count], pre: false)
      inside = emit(SPV.opLogicalAnd, boolType(), [inside, below], pre: false)
    } else if dim != 5 {
      let level = emit(SPV.opBitcast, unsigned, [lod], pre: false)
      let count = emit(SPV.opBitcast, unsigned, [levels], pre: false)
      let below = emit(SPV.opULessThan, boolType(), [level, count], pre: false)
      inside = emit(SPV.opLogicalAnd, boolType(), [inside, below], pre: false)
    }

    // The access, and its channels kept or zeroed.
    let fetched = newId()
    var out = inst
    out.w[1] = fetched
    body.append(out)
    if nonUniform[Int(image)] {
      markNonUniform(fetched)
      nonUniform[Int(w[1])] = true
      markNonUniform(w[1])
      needNonUniform = true
    }
    let zero = findConstant(element, 0)
    var chosen: [UInt32] = []
    for k in 0..<channels {
      let c = emit(SPV.opCompositeExtract, element, [fetched, UInt32(k)], pre: false)
      chosen.append(emit(SPV.opSelect, element, [inside, c, zero], pre: false))
    }
    emitAs(SPV.opCompositeConstruct, w[0], w[1], chosen, pre: false)
    return true
  }
}
