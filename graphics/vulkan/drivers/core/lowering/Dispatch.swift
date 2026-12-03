// SPDX-License-Identifier: BSD-3-Clause

// Dispatch from a base workgroup: a compute pipeline made with the dispatch-base flag numbers its workgroups from the base the
// command gives (vkCmdDispatchBase), not from zero. The hardware's dispatch counts from zero, so each use of WorkgroupId and
// GlobalInvocationId becomes a read of a Private variable, filled before anything else runs from the built-in plus the base
// in the root block (`RootBlock.dispatchBase`): WorkgroupId + base, and GlobalInvocationId + base * the workgroup's size. NumWorkgroups
// and LocalInvocationId are the dispatch's own and stay as they are.

extension Rewriter {
  /// The workgroup's size as three ids of 32-bit unsigned constants: the constant the program decorates WorkgroupSize (a
  /// specialized size has been folded to constants), or the entry point's LocalSize or LocalSizeId.
  mutating func workgroupSizeIds() throws(LoweringError) -> [UInt32] {
    for g in m.globals where g.op == SPVConst.opConstantComposite && g.w.count == 5 && check(g.w[1]) {
      if decoration(g.w[1], SPV.decBuiltIn) == SPV.builtInWorkgroupSize { return [g.w[2], g.w[3], g.w[4]] }
    }
    for e in m.executionModes where e.w.count >= 5 && e.w[0] == entryFunction {
      if e.op == SPV.opExecutionMode && e.w[1] == SPV.executionModeLocalSize { return [uint(UInt64(e.w[2])), uint(UInt64(e.w[3])), uint(UInt64(e.w[4]))] }
      if e.op == SPV.opExecutionModeId && e.w[1] == SPV.executionModeLocalSizeId { return [e.w[2], e.w[3], e.w[4]] }
    }
    throw .unsupported("a dispatch from a base workgroup in a program with no workgroup size the lowering can read")
  }

  /// The entry function's start for a compute shader made for dispatch from a base: each used WorkgroupId and
  /// GlobalInvocationId filled.
  mutating func dispatchPrologue() throws(LoweringError) {
    for vi in vars.indices where vars[vi].kind == .dispatchBuiltin && vars[vi].used {
      let v = vars[vi]
      let uintT = uintType()
      // The hardware's value, from a built-in of its own (the program's variable is a Private one now).
      let input = newVariable(pointerType(SPV.input, v.leaf), storage: SPV.input)
      decorate(input, SPV.decBuiltIn, [v.builtin])
      extraInterface.append((id: input, isInput: true))
      let hardware = emit(SPV.opLoad, v.leaf, [input], pre: true)

      var sizes: [UInt32] = []
      if v.builtin == SPV.builtInGlobalInvocationId { sizes = try workgroupSizeIds() }
      var components: [UInt32] = []
      for k in 0..<3 {
        let at = offset(rootAddress(), by: UInt64(RootBlock.dispatchBaseOffset + 4 * k), pre: true)
        var base = loadWord(at: at, pre: true)
        if v.builtin == SPV.builtInGlobalInvocationId { base = emit(SPV.opIMul, uintT, [base, sizes[k]], pre: true) }
        let lane = emit(SPV.opCompositeExtract, uintT, [hardware, UInt32(k)], pre: true)
        components.append(emit(SPV.opIAdd, uintT, [lane, base], pre: true))
      }
      let value = emit(SPV.opCompositeConstruct, v.leaf, components, pre: true)
      pre.append(RawInst(SPV.opStore, [v.id, value]))
    }
  }
}
