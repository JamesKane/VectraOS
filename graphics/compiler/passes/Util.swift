// SPDX-License-Identifier: BSD-3-Clause

// What the passes share: replacing values and counting uses.

extension Function {
  /// The final replacement of a value in a replacement table (chains are
  /// followed; -1 or out of range means itself).
  func resolve(_ v: ValueID, _ repl: [ValueID]) -> ValueID {
    var x = v
    var steps = 0
    while x < repl.count && repl[x] >= 0 && repl[x] != x {
      x = repl[x]
      steps += 1
      if steps > repl.count { break }
    }
    return x
  }

  /// For a pass about to split block `b`, whose terminator is at the end of `tail`: a loop header keeps its annotation and its
  /// phis alone and branches to a new plain block that takes the rest, and that block is the one to split. A header that was
  /// its own continue target hands that to the new block. Returns the block to split (`b` if it heads no loop).
  public mutating func isolateLoopHeader(_ b: BlockID, tail: [Int]) -> BlockID {
    guard blocks[b].kind == .loop, let last = tail.last else { return b }
    let rest = addBlock()
    let phis = blocks[b].insts.prefix { insts[$0].op == .phi }.count
    blocks[rest].insts = Array(blocks[b].insts[phis...])
    blocks[b].insts = Array(blocks[b].insts[..<phis])
    for succ in insts[last].blocks {
      for pid in blocks[succ].insts where insts[pid].op == .phi {
        for n in 0..<insts[pid].blocks.count where insts[pid].blocks[n] == b { insts[pid].blocks[n] = rest }
      }
    }
    append(Inst(.br, .void, [], blocks: [rest]), to: b)
    if blocks[b].continueTarget == b { blocks[b].continueTarget = rest }
    return rest
  }

  /// For a backend split of block `b` at position `pos` (instructions before it stay, the rest moves on): isolates a loop header
  /// as above, the terminator being the last instruction of the block. Returns the block to split and the position in it.
  public mutating func isolateLoopHeader(_ b: BlockID, at pos: Int) -> (block: BlockID, pos: Int) {
    guard blocks[b].kind == .loop, let last = blocks[b].insts.last else { return (b, pos) }
    let phis = blocks[b].insts.prefix { insts[$0].op == .phi }.count
    let rest = isolateLoopHeader(b, tail: [last])
    return (rest, pos - phis)
  }

  /// Rewrite every operand of every placed instruction through a table.
  mutating func apply(_ repl: [ValueID]) {
    for b in blocks {
      for id in b.insts {
        for k in 0..<insts[id].args.count { insts[id].args[k] = resolve(insts[id].args[k], repl) }
      }
    }
  }

  /// How many placed instructions use each value.
  func useCounts() -> [Int] {
    var n = [Int](repeating: 0, count: values.count)
    for b in blocks {
      for id in b.insts {
        for a in insts[id].args { n[a] += 1 }
      }
    }
    return n
  }

  /// The instruction defining `v`, if it is a placed one.
  func def(_ v: ValueID) -> Inst? {
    if case .inst(let id) = values[v].kind { return insts[id] }
    return nil
  }
}

/// The element lanes of a constant value as bits.
func constantLanes(_ f: Function, _ v: ValueID) -> [UInt64]? {
  switch f.values[v].kind {
  case .constant(let b): return [b]
  case .constVec(let es):
    var r: [UInt64] = []
    for e in es {
      guard let b = f.constantBits(e) else { return nil }
      r.append(b)
    }
    return r
  default: return nil
  }
}
