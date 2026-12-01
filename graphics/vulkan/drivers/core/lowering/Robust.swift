// SPDX-License-Identifier: BSD-3-Clause

// Robust buffer access (robustBufferAccess, Vulkan 1.0). With `LoweringLayout.robustBuffers`, every load, store and
// atomic through a pointer made from a buffer is checked against the range the buffer's descriptor holds, and the
// vertex fetches against the range of their vertex buffer's bytes (Vertex.swift):
//
//   - an access that isn't wholly inside [buffer address, address + range) is sent to the device's scratch memory
//     (RootBlock.scratchOffset) instead: a load reads its zeros (so it returns zero, one of the values Vulkan allows),
//     a store or an atomic lands in the part that only they touch, so a write past the range changes nothing of the
//     buffer, and no other buffer;
//   - the choice is a select between two addresses, not a branch: the checked access is the same instruction on the
//     address it chose, so the structure of the program, its loops and its phis, is what the program wrote.
//
// What the check costs, per access: the address's offset from the buffer's start, two compares and a select (about
// six integer instructions), and per used buffer in a function, one more load, of the descriptor's range. Without
// the flag the lowering adds nothing, and the root block has no scratch.

extension Rewriter {
  // MARK: what the lowering knows of a pointer

  func getBuf(_ id: UInt32) -> BufInfo? { Int(id) < bufInfo.count ? bufInfo[Int(id)] : nil }

  mutating func setBuf(_ id: UInt32, _ info: BufInfo) {
    while bufInfo.count <= Int(id) { bufInfo.append(nil) }
    bufInfo[Int(id)] = info
  }

  // MARK: sizes

  /// The bytes an access of the type touches in a buffer, from the layout decorations the block carries; nil for a type
  /// that has none (a runtime array as a whole, an opaque type).
  func accessBytes(_ t: UInt32, matrixStride: UInt32 = 0, rowMajor: Bool = false, depth: Int = 0) -> UInt64? {
    guard depth < 16 else { return nil }
    switch typeOf(t) {
    case .int(let w, _)?, .float(let w)?: return UInt64(max(1, w / 8))
    case .bool?: return 4
    case .vector(let e, let n)?:
      guard let s = accessBytes(e, depth: depth + 1) else { return nil }
      return s * UInt64(n)
    case .matrix(let column, let n)?:
      guard case .vector(let e, let rows)? = typeOf(column), let s = accessBytes(e, depth: depth + 1) else { return nil }
      let stride = UInt64(matrixStride != 0 ? matrixStride : UInt32(s) * UInt32(rowMajor ? n : (rows == 3 ? 4 : rows)))
      // Column-major, a column is a vector at each stride; row-major, a row is.
      if rowMajor { return stride * UInt64(rows - 1) + s * UInt64(n) }
      return stride * UInt64(n - 1) + s * UInt64(rows)
    case .array(let e, let length)?:
      guard let count = constant(length), count > 0, let element = accessBytes(e, matrixStride: matrixStride, rowMajor: rowMajor, depth: depth + 1)
      else { return nil }
      let stride = UInt64(decoration(t, SPV.decArrayStride) ?? UInt32(element))
      return stride * (count - 1) + element
    case .structure(let members)?:
      var end: UInt64 = 0
      for (k, member) in members.enumerated() {
        let offset = UInt64(memberDecoration(t, UInt32(k), SPV.decOffset) ?? 0)
        let stride = memberDecoration(t, UInt32(k), SPV.decMatrixStride) ?? 0
        let row = hasMemberDecoration(t, UInt32(k), SPV.decRowMajor)
        guard let s = accessBytes(member, matrixStride: stride, rowMajor: row, depth: depth + 1) else { return nil }
        end = max(end, offset + s)
      }
      return end
    case .pointer?: return 8
    default: return nil
    }
  }

  func hasMemberDecoration(_ id: UInt32, _ member: UInt32, _ kind: UInt32) -> Bool {
    for a in m.annotations
    where a.op == SPV.opMemberDecorate && a.w.count >= 3 && a.w[0] == id && a.w[1] == member && a.w[2] == kind { return true }
    return false
  }

  // MARK: the check

  /// The pointer to use for an access of `type` through `pointer` (a lowered pointer, after its variable is replaced):
  /// the pointer itself if the access is wholly inside the buffer, else one into scratch memory, a store's sink if
  /// `write`, else the zeros. Pointers the lowering can't bound (one that came through a call, a select or a phi) are
  /// refused rather than left unchecked.
  mutating func boundedPointer(_ pointer: UInt32, type: UInt32, write: Bool) throws(LoweringError) -> UInt32 {
    guard let info = getBuf(pointer) else {
      throw .unsupported("an access through a buffer pointer the lowering can't follow to its buffer (robust buffer access)")
    }
    if info.safe { return pointer }
    guard let size = accessBytes(type), size > 0 else { throw .unsupported("an access of a type with no size in a buffer") }
    guard size <= UInt64(RootBlock.scratchBytes) else {
      throw .unsupported("an access of \(size) bytes, past the \(RootBlock.scratchBytes) the scratch memory holds (robust buffer access)")
    }
    let address = emit(SPV.opConvertPtrToU, ulongType(), [pointer], pre: false)
    let from = emit(SPV.opISub, ulongType(), [address, info.base], pre: false)
    let below = emit(SPV.opULessThan, boolType(), [from, info.range], pre: false)
    let left = emit(SPV.opISub, ulongType(), [info.range, from], pre: false)
    let fits = emit(SPV.opUGreaterThanEqual, boolType(), [left, ulong(size)], pre: false)
    let inside = emit(SPV.opLogicalAnd, boolType(), [below, fits], pre: false)
    let chosen = emit(SPV.opSelect, ulongType(), [inside, address, write ? sinkAddress() : scratchAddress()], pre: false)
    return emit(SPV.opConvertUToPtr, info.pointerType, [chosen], pre: false)
  }

  /// Whether the instruction's operand ids name pointers the lowering made from buffers, where it can't follow them.
  func refuseBufferPointers(_ inst: RawInst) throws(LoweringError) {
    guard layout.robustBuffers else { return }
    for at in Rewriter.pointerWords(inst) where at < inst.w.count {
      let id = inst.w[at]
      if (inst.op == SPV.opFunctionCall || inst.op == SPV.opSelect || inst.op == SPV.opPhi || inst.op == SPV.opCopyMemorySized), isLoweredPointer(id) {
        throw .unsupported("a buffer pointer passed to a call, a select, a phi or a sized copy (robust buffer access)")
      }
    }
  }

  /// An atomic on a buffer's word: the pointer bounded, the rest as the program has it.
  mutating func rewriteAtomic(_ inst: RawInst) throws(LoweringError) {
    var out = inst
    let at = inst.op == SPV.opAtomicStore ? 0 : 2
    guard at < inst.w.count else { throw .malformed("an atomic needs a pointer") }
    let pointer = inst.w[at]
    if check(pointer), varOf[Int(pointer)] >= 0 { out.w[at] = try substitute(Int(varOf[Int(pointer)]), inst) }
    if isLoweredPointer(pointer) {
      // The value's type: the result's, or an AtomicStore's value's.
      let value = inst.op == SPV.opAtomicStore ? (inst.w.count > 3 && check(inst.w[3]) ? idType[Int(inst.w[3])] : 0) : inst.w[0]
      out.w[at] = try boundedPointer(out.w[at], type: value, write: true)
    }
    body.append(out)
  }

  /// OpCopyMemory between a buffer and anything: a bounded load and a bounded store.
  mutating func rewriteCopy(_ inst: RawInst) throws(LoweringError) {
    let w = inst.w
    guard w.count >= 2, check(w[0]), check(w[1]), case .pointer(_, let pointee)? = typeOf(idType[Int(w[0])]) else {
      throw .malformed("OpCopyMemory needs a target and a source")
    }
    var target = w[0]
    var source = w[1]
    if varOf[Int(target)] >= 0 { target = try substitute(Int(varOf[Int(target)]), inst) }
    if varOf[Int(source)] >= 0 { source = try substitute(Int(varOf[Int(source)]), inst) }
    if isLoweredPointer(source) { source = try boundedPointer(source, type: pointee, write: false) }
    if isLoweredPointer(w[0]) { target = try boundedPointer(target, type: pointee, write: true) }
    let value = newId()
    let alignment = self.alignment(pointee)
    body.append(RawInst(SPV.opLoad, [pointee, value, source] + (isLoweredPointer(w[1]) ? [SPV.memoryAccessAligned, alignment] : [])))
    body.append(RawInst(SPV.opStore, [target, value] + (isLoweredPointer(w[0]) ? [SPV.memoryAccessAligned, alignment] : [])))
  }
}
