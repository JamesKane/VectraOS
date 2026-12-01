// SPDX-License-Identifier: BSD-3-Clause

// Zero-initialized workgroup memory (VK_KHR_zero_initialize_workgroup_memory; SPIR-V's Workgroup variable with an OpConstantNull
// initializer). The compute entry point starts by clearing each such variable, and then waits at a workgroup barrier, so that no
// invocation reads or writes the variable before every word is zero.
//
// The invocations share the work: with `n` of them in the workgroup, invocation `k` clears words `k`, `k + n`, `k + 2n`...
// unrolled for the rounds the variable's size needs. A round that would run past the end clamps the word's index to the last
// one, so the last word is cleared more than once (every store is zero, so the repeats are harmless) and no branch is needed.
// Bytes after the last whole word are cleared by every invocation.

extension Lowerer {
  /// The most rounds of stores a variable is cleared in (a 16 KiB variable by a workgroup of one invocation is 4096).
  private static let zeroRounds = 4096

  mutating func zeroInitializeWorkgroupMemory(_ head: SPIRVInstruction) throws(CompileError) {
    let n = Int(out.localSize.x) * Int(out.localSize.y) * Int(out.localSize.z)
    var cleared = false
    var lid: ValueID?
    for v in m.variables where v.storage == StorageClass.workgroup && v.initializer != 0 {
      guard case .pointer(_, let pointee)? = m.type(v.type) else { continue }
      guard m.constant(v.initializer)?.kind == .null else {
        throw fail(head, "a Workgroup variable's initializer must be OpConstantNull")
      }
      let (size, _) = try sizeAlign(pointee, head)
      let words = size / 4
      let rounds = (words + n - 1) / n
      guard rounds <= Lowerer.zeroRounds else { throw fail(head, "a Workgroup variable of \(size) bytes is too big to clear") }
      let p = try variablePointer(v, head)
      let id = lid ?? emit(.builtin, .i32, [], imm: IRBuiltin.localInvocationIndex, imm2: -1)
      lid = id
      let zero = cInt(.i32, 0)
      for r in 0..<rounds {
        var index = r == 0 ? id : emit(.iadd, .i32, [id, cInt(.i32, r * n)])
        if (r + 1) * n > words {
          let past = emit(.icmp, .bool, [index, cInt(.i32, words)], imm: ICmpPred.uge)
          index = emit(.select, .i32, [past, cInt(.i32, words - 1), index])
        }
        let at = emit(.ptradd, .ptr(.workgroup), [p, emit(.shl, .i32, [index, cInt(.i32, 2)])])
        f.append(Inst(.store, .void, [at, zero], imm: 4, imm2: 0), to: cur)
      }
      for byte in (words * 4)..<size {
        let at = emit(.ptradd, .ptr(.workgroup), [p, cInt(.i32, byte)])
        f.append(Inst(.store, .void, [at, f.constant(.i8, 0)], imm: 1, imm2: 0), to: cur)
      }
      cleared = true
    }
    // Execution scope Workgroup, memory scope Workgroup, AcquireRelease and WorkgroupMemory.
    if cleared { f.append(Inst(.barrier, .void, [], imm: 2, imm2: 2 << 32 | 0x108), to: cur) }
  }
}
