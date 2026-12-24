// SPDX-License-Identifier: Apache-2.0

// Placing a compiled graph (Graph.swift) in memory and building the TCB chain that runs it: the layout of the
// buffers, the addresses written into the rodata, the descriptor and the text, and the chain of init, segment MMU
// and task TCBs and the hold TCB behind them. Pure logic over byte arrays; the driver copies the results to the
// memory the NPU reads.
//
// The placement (what is allocated, how much, where each task's stack and private data lie, which tasks share them)
// and the TCBs' fields follow Arm China's Compass NPU user-mode driver (Apache-2.0, Copyright (C) 2023-2025 Arm
// Technology (China) Co. Ltd.), src/zhouyi_v3x/common/graph_v3x.cpp (collect_fm_sections), job_v3x.cpp
// (setup_job_buffers, setup_reuse_buffer, setup_sg_common_buffer), job_base.cpp (setup_rodata, setup_remap) and
// zhouyi_v3/job_v3.cpp (setup_tcb_chain, setup_task_tcb, config_tcb_smmu) at commit 2868d53 (4.3.0). The code is our
// own, written from those files' structures; it copies none of it. Where we differ: one memory region holds
// everything but the weights, all of it within 2 GiB of the base ASID 0 and ASID 1 have (zhouyi-npu 02 section 2.8), no
// global memory (the Sky1 has none, 03 section 3.6), and the hold TCB is the driver's (zhouyi-npu 02 section 2.5.2).

public enum ZhouyiPage {
  public static let size = 4096
  public static func up(_ n: Int) -> Int { (n + size - 1) & ~(size - 1) }
}

/// Where a graph's buffers lie, as byte offsets from the start of the work region (everything but the weights),
/// and how big the two regions are.
public struct ZhouyiLayout: Equatable, Sendable {
  public var tasksPerGroup: Int
  public var cores: Int
  public var groups: Int
  public var textOffset = 0
  public var rodataOffset = 0
  public var descriptorOffset = 0
  public var tcbOffset = 0
  public var holdOffset = 0
  public var printfOffset = 0
  public var stackOffset = 0
  public var privateOffset = 0
  public var reuseOffset = 0
  public var zeroCopyOffset = 0
  /// The offset of each reuse section.
  public var reuseOffsets: [Int] = []
  /// The size of the work region, and of the weights'.
  public var workSize = 0
  public var weightSize = 0
  /// The stack and private data set of each group: groups after an "all precursors" group reuse an earlier set.
  public var setOfGroup: [Int] = []
  public var sets = 0
  public var stackStride = 0
  public var privateStrides: [Int] = []
  /// How many TCBs the chain holds: the init TCB, the segment MMU TCBs and the tasks.
  public var segmentMMUTCBs: Int { (cores + 1) / 2 }
  public var firstTaskIndex: Int { 1 + segmentMMUTCBs }
  public var tcbCount: Int { firstTaskIndex + groups * tasksPerGroup }

  public func taskIndex(group: Int, task: Int) -> Int { firstTaskIndex + group * tasksPerGroup + task }
  public func privateDataOffset(set: Int) -> Int {
    var o = privateOffset
    for i in 0..<set { o += tasksPerGroup * privateStrides[i] }
    return o
  }

  /// Plans `graph` for a unit whose cores have `tasksPerGroup` TECs, `cores` cores.
  public static func make(_ graph: ZhouyiGraph, tecs: Int, cores: Int) throws(ZhouyiGraphError) -> ZhouyiLayout {
    guard tecs >= 1, cores >= 1 else { throw ZhouyiGraphError("the unit has no TEC or no core") }
    var layout = ZhouyiLayout(tasksPerGroup: tecs, cores: cores, groups: graph.subgraphs.count)
    var o = 0
    func take(_ bytes: Int) -> Int {
      let at = o
      o += ZhouyiPage.up(max(bytes, 1))
      return at
    }
    // The text, with 16 bytes after it the vendor keeps for a debugger.
    layout.textOffset = take(graph.text.size + 16)
    layout.rodataOffset = take(graph.rodata.size)
    layout.descriptorOffset = take(graph.descriptor.size)
    layout.tcbOffset = take(layout.tcbCount * ZhouyiTCB.size)
    layout.holdOffset = take(ZhouyiTCB.stubOffset + ZhouyiTCB.stub.count)
    var printfSize = 0
    for sg in graph.subgraphs where sg.printfSize > 0 { printfSize = layout.groups * ZhouyiPage.size }
    layout.printfOffset = take(printfSize)

    // Which groups share a stack and private data (setup_sg_common_buffer): a group that waits for all before it
    // reuses the sets of those before, in order, then allocates again.
    var allocatedBy: [Int] = []
    var reuseIndex = 0
    var depAll = false
    for g in 0..<layout.groups {
      if graph.subgraphs[g].precursors == ZhouyiDependency.all {
        reuseIndex = 0
        depAll = true
      }
      if depAll && reuseIndex < allocatedBy.count {
        layout.setOfGroup.append(layout.setOfGroup[allocatedBy[reuseIndex]])
        reuseIndex += 1
        continue
      }
      depAll = false
      layout.setOfGroup.append(layout.sets)
      layout.sets += 1
      allocatedBy.append(g)
    }
    let stackPages = max(1, ZhouyiPage.up(Int(graph.stackAlignBytes)) / ZhouyiPage.size)
    let stackAlign = stackPages * ZhouyiPage.size
    layout.stackStride = (Int(graph.stackSize) + stackAlign - 1) / stackAlign * stackAlign
    layout.stackOffset = take(layout.sets * tecs * layout.stackStride)
    layout.privateStrides = [Int](repeating: 0, count: layout.sets)
    for g in 0..<layout.groups {
      let s = layout.setOfGroup[g]
      layout.privateStrides[s] = max(layout.privateStrides[s], ZhouyiPage.up(Int(graph.subgraphs[g].privateDataSize)))
    }
    var privateTotal = 0
    for s in 0..<layout.sets { privateTotal += tecs * layout.privateStrides[s] }
    layout.privateOffset = take(privateTotal)

    // The reuse sections, one after another, each on a page (the vendor's alignments are 32 bytes and a page).
    layout.reuseOffset = o
    for r in graph.reuses {
      guard r.align <= UInt32(ZhouyiPage.size) else { throw ZhouyiGraphError("a reuse section wants alignment \(r.align), beyond a page") }
      layout.reuseOffsets.append(take(Int(r.size)))
    }
    layout.zeroCopyOffset = take(Int(graph.zeroCopyBytes))
    // The vendor allocates 0x800 more than the buffers need (get_alloc_pad_size).
    o += ZhouyiPage.size
    layout.workSize = o
    layout.weightSize = ZhouyiPage.up(Int(graph.weightBytes) + 0x800)
    return layout
  }
}

/// A graph placed: the buffers' contents as the NPU reads them and where the chain starts.
public struct ZhouyiPlaced: Sendable {
  public var layout: ZhouyiLayout
  public var text: [UInt8]
  public var rodata: [UInt8]
  public var descriptor: [UInt8]
  /// The init TCB, the segment MMU TCBs and the task TCBs, at `layout.tcbOffset` of the work region.
  public var tcbs: [UInt8]
  /// The hold TCB and its stub, at `layout.holdOffset`.
  public var hold: [UInt8]
  /// The device addresses: the chain's head, the last task TCB's address and the pointer the interrupt reports for it
  /// (an offset from the ASID 0 base), the hold TCB's address.
  public var head: UInt64
  public var lastTaskAddress: UInt64
  public var lastTaskPointer: UInt32
  public var holdAddress: UInt64
  public var patched = 0
  public var remapped = 0
}

public enum ZhouyiLoader {
  /// The base the driver gives the ASIDs 0 and 1 (zhouyi(3)): the CIX Sky1's RAM starts there, and the unit's offsets from it reach 2 GiB on.
  public static let ramBase: UInt64 = 0x8000_0000
  /// How far from its base the driver places anything.
  public static let reach: UInt64 = 1 << 31

  /// Whether `size` bytes at device address `address` are a place for the unit's memory: on a page, inside the reach, and not at its base, whose
  /// offset, 0, means none.
  public static func holds(_ address: UInt64, _ size: UInt64) -> Bool {
    address > ramBase && address & 0xFFF == 0 && address - ramBase <= reach && size <= reach - (address - ramBase)
  }

  /// `graph`'s text, rodata and descriptor with every address written (`setup_rodata`, `setup_remap`), and the TCB
  /// chain, for a work region at device address `work` and a weight region at `weights`. `file` is the graph's file.
  public static func place(
    _ graph: ZhouyiGraph, file: ZhouyiBytes, layout: ZhouyiLayout, work: UInt64, weights: UInt64, gridID: UInt16 = 1,
    asidBase: UInt64 = 0
  ) throws(ZhouyiGraphError) -> ZhouyiPlaced {
    guard let textBytes = file.bytes(graph.text.offset, graph.text.size), var rodata = file.bytes(graph.rodata.offset, graph.rodata.size),
      var descriptor = file.bytes(graph.descriptor.offset, graph.descriptor.size)
    else { throw ZhouyiGraphError("the text, rodata or descriptor lies outside the file") }
    var text = textBytes
    func offset(_ address: UInt64) -> UInt32 { zhouyiOffset(address, base: asidBase) }

    // The parameters: each word becomes the base of its buffer plus the sub-section's offset, under the mask.
    var placed = ZhouyiPlaced(
      layout: layout, text: [], rodata: [], descriptor: [], tcbs: [], hold: [], head: 0, lastTaskAddress: 0, lastTaskPointer: 0, holdAddress: 0)
    for p in graph.params {
      let base: UInt64
      if p.isReuse {
        base = work + UInt64(layout.reuseOffsets[p.section])
      } else if graph.statics[p.section].type == ZhouyiSubSectionType.zeroCopyConstant {
        base = work + UInt64(layout.zeroCopyOffset) + UInt64(graph.statics[p.section].dstOffset)
      } else {
        base = weights + UInt64(graph.statics[p.section].dstOffset)
      }
      let value = offset(base) &+ p.subOffset
      let at = Int(p.offsetInMap)
      if at < rodata.count {
        put32(&rodata, at, (value & p.mask) | (get32(rodata, at) & ~p.mask))
      } else {
        put32(&descriptor, at - rodata.count, (value & p.mask) | (get32(descriptor, at - rodata.count) & ~p.mask))
      }
      placed.patched += 1
    }
    // The remap entries: a word in one of the three sections gets the address of another.
    func sectionBase(_ kind: UInt32) -> UInt64 {
      switch kind {
      case 0: return work + UInt64(layout.rodataOffset)
      case 1: return work + UInt64(layout.descriptorOffset)
      default: return work + UInt64(layout.textOffset)
      }
    }
    for r in graph.remaps {
      let value = offset(sectionBase(r.nextType)) &+ r.nextOffset
      let at = Int(r.entryOffset)
      switch r.type {
      case 0:
        guard at + 4 <= rodata.count else { throw ZhouyiGraphError("a remap entry lies outside the rodata") }
        put32(&rodata, at, value)
      case 1:
        guard at + 4 <= descriptor.count else { throw ZhouyiGraphError("a remap entry lies outside the descriptor") }
        put32(&descriptor, at, value)
      default:
        guard at + 4 <= text.count else { throw ZhouyiGraphError("a remap entry lies outside the text") }
        put32(&text, at, value)
      }
      placed.remapped += 1
    }
    placed.text = text
    placed.rodata = rodata
    placed.descriptor = descriptor

    // The chain.
    let tcbBase = work + UInt64(layout.tcbOffset)
    func address(_ index: Int) -> UInt64 { tcbBase + UInt64(index * ZhouyiTCB.size) }
    func low(_ a: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: a) }
    var chain = [UInt8](repeating: 0, count: layout.tcbCount * ZhouyiTCB.size)
    func put(_ t: ZhouyiTCB, _ index: Int) {
      for i in 0..<ZhouyiTCB.size { chain[index * ZhouyiTCB.size + i] = t.bytes[i] }
    }
    // The init TCB (the grid): its next skips the segment MMU TCBs behind it.
    put(
      ZhouyiTCB.gridInit(
        next: low(address(layout.firstTaskIndex)), segmentMMUCount: layout.segmentMMUTCBs, gridID: gridID, asid0: asidBase, asid1: asidBase),
      0)
    // One segment MMU TCB for each two cores, the slot of each core with the remap and sharing enabled (config_tcb_smmu
    // with no configuration in the file).
    for j in 0..<layout.segmentMMUTCBs {
      var t = ZhouyiTCB.segmentMMU()
      if 2 * j + 1 < layout.cores { t.set(88, ZhouyiTCB.segmentMMUControl) }
      put(t, 1 + j)
    }
    let printfBase = work + UInt64(layout.printfOffset)
    let tecs = layout.tasksPerGroup
    var last = ZhouyiTCB()
    for g in 0..<layout.groups {
      let sg = graph.subgraphs[g]
      let set = layout.setOfGroup[g]
      for t in 0..<tecs {
        let index = layout.taskIndex(group: g, task: t)
        let isLastOfGrid = g == layout.groups - 1 && t == tecs - 1
        // The chain is one list: each task's next is the following TCB; the last is linked to the hold TCB below.
        var tcb = ZhouyiTCB.task(
          index: t, count: tecs, next: isLastOfGrid ? 0 : low(address(index + 1)),
          startPC: offset(work + UInt64(layout.textOffset)) &+ sg.textOffset, tcbPointer: offset(address(index)),
          gridID: gridID, core: UInt16(g % layout.cores), eventsOnly: true)
        var flag = tcb.flag
        var interrupt = tcb.interrupt
        if isLastOfGrid {
          flag |= ZhouyiTCB.Flag.gridEnd
          interrupt |= ZhouyiTCBInterrupt.cluster
          if layout.groups == 1 {
            // A graph of one group: the core-level interrupt, and no grid end.
            flag &= ~ZhouyiTCB.Flag.gridEnd
            interrupt |= ZhouyiTCBInterrupt.core
          }
        }
        if t == 0 {
          switch sg.precursors {
          case ZhouyiDependency.immediate: flag |= ZhouyiTCB.Flag.dependImmediate
          case ZhouyiDependency.all: if layout.groups != 1 { flag |= ZhouyiTCB.Flag.dependAll }
          default: break
          }
        }
        tcb.set(ZhouyiTCB.Field.flag, flag)
        tcb.set(ZhouyiTCB.Field.interrupt, interrupt)
        let stack = work + UInt64(layout.stackOffset + (set * tecs + t) * layout.stackStride)
        tcb.set(ZhouyiTCB.Field.stack, offset(stack))
        tcb.set(ZhouyiTCB.Field.rodata, offset(work + UInt64(layout.rodataOffset)) &+ sg.rodataOffset)
        if layout.privateStrides[set] > 0 {
          let data = work + UInt64(layout.privateDataOffset(set: set) + t * layout.privateStrides[set])
          tcb.set(ZhouyiTCB.Field.privateData, offset(data))
        }
        if sg.printfSize > 0 { tcb.set(ZhouyiTCB.Field.printf, offset(printfBase) &+ UInt32(g * ZhouyiPage.size + 1024 * t)) }
        put(tcb, index)
        last = tcb
      }
    }
    // The hold TCB (zhouyi-npu 02 section 2.5.2): a copy of the last task TCB, a task of group end, with the stub.
    let holdAddress = work + UInt64(layout.holdOffset)
    let lastIndex = layout.tcbCount - 1
    placed.lastTaskAddress = address(lastIndex)
    placed.lastTaskPointer = offset(address(lastIndex))
    placed.holdAddress = holdAddress
    let hold = ZhouyiTCB.hold(
      copying: last, startPC: offset(holdAddress) &+ UInt32(ZhouyiTCB.stubOffset), tcbPointer: offset(holdAddress))
    var holdBytes = [UInt8](repeating: 0, count: ZhouyiTCB.stubOffset + ZhouyiTCB.stub.count)
    for i in 0..<ZhouyiTCB.size { holdBytes[i] = hold.bytes[i] }
    for (i, b) in ZhouyiTCB.stub.enumerated() { holdBytes[ZhouyiTCB.stubOffset + i] = b }
    let linked = lastIndex * ZhouyiTCB.size + ZhouyiTCB.Field.next
    put32(&chain, linked, low(holdAddress))
    placed.tcbs = chain
    placed.hold = holdBytes
    placed.head = tcbBase
    return placed
  }

  /// The graph's weights and zero-copy constants copied to where the layout puts them: `weights` receives the
  /// constant sections, `zeroCopy` the others, each at its section's destination offset.
  public static func copyWeights(
    _ graph: ZhouyiGraph, file: ZhouyiBytes, weights: UnsafeMutableRawPointer, zeroCopy: UnsafeMutableRawPointer
  ) -> Bool {
    for s in graph.statics where s.size > 0 {
      let destination =
        s.type == ZhouyiSubSectionType.zeroCopyConstant ? unsafe zeroCopy + Int(s.dstOffset) : unsafe weights + Int(s.dstOffset)
      let ok = unsafe file.copy(graph.weight.offset + Int(s.srcOffset), Int(s.size), to: destination)
      if !ok { return false }
    }
    return true
  }

  /// The index of the greatest of `output`'s values and the value (the first of equal values), reading the bytes as
  /// signed or unsigned 8-bit, or 16-bit, by `dataType`; nil for a type not read.
  public static func top1(_ output: [UInt8], dataType: UInt32) -> (index: Int, value: Int)? {
    var best = -1
    var bestValue = Int.min
    switch dataType {
    case 2, 3:
      for i in 0..<output.count {
        let v = dataType == 3 ? Int(Int8(bitPattern: output[i])) : Int(output[i])
        if v > bestValue { bestValue = v; best = i }
      }
    case 4, 5:
      for i in 0..<(output.count / 2) {
        let w = UInt16(output[2 * i]) | UInt16(output[2 * i + 1]) << 8
        let v = dataType == 5 ? Int(Int16(bitPattern: w)) : Int(w)
        if v > bestValue { bestValue = v; best = i }
      }
    default: return nil
    }
    return best < 0 ? nil : (best, bestValue)
  }

  static func get32(_ bytes: [UInt8], _ o: Int) -> UInt32 {
    UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24
  }

  static func put32(_ bytes: inout [UInt8], _ o: Int, _ v: UInt32) {
    for i in 0..<4 { bytes[o + i] = UInt8(truncatingIfNeeded: v >> UInt32(8 * i)) }
  }
}

// MARK: - Tensors placed by the client

/// A word of the work region that holds a tensor's address, and what it is to hold once the tensor is somewhere else.
public struct ZhouyiWordPatch: Equatable, Sendable {
  public var workOffset: Int
  public var value: UInt32
}

extension ZhouyiLoader {
  /// The parameters that hold an address inside `tensor`: those of its reuse section whose offset lies in its range.
  /// A graph may reach one tensor through several words, and through addresses inside it (a layer that writes the
  /// upper part of an output), so moving the tensor moves each of them by the same distance.
  public static func addressWords(_ graph: ZhouyiGraph, _ tensor: ZhouyiTensor) -> [ZhouyiParam] {
    var out: [ZhouyiParam] = []
    let end = UInt64(tensor.offset) + UInt64(tensor.size)
    for p in graph.params where p.isReuse && p.section == tensor.section && p.subOffset >= tensor.offset && UInt64(p.subOffset) < end {
      out.append(p)
    }
    return out
  }

  /// Why `tensor` can't be put in a buffer of the client's, or nil if it can: some word of the graph must hold its
  /// own start.
  public static func movable(_ graph: ZhouyiGraph, _ tensor: ZhouyiTensor) -> String? {
    for p in addressWords(graph, tensor) where p.subOffset == tensor.offset { return nil }
    return "no word of the graph holds its address"
  }

  /// The words of the work region to rewrite so that `tensor` is at device address `address`: each word of
  /// `addressWords` takes the address plus its distance into the tensor, under its mask, the bits outside the mask
  /// as they were placed.
  public static func patches(
    _ graph: ZhouyiGraph, layout: ZhouyiLayout, placed: ZhouyiPlaced, tensor: ZhouyiTensor, address: UInt64, asidBase: UInt64 = 0
  ) -> [ZhouyiWordPatch] {
    var out: [ZhouyiWordPatch] = []
    for p in addressWords(graph, tensor) {
      let value = zhouyiOffset(address &+ UInt64(p.subOffset - tensor.offset), base: asidBase)
      let at = Int(p.offsetInMap)
      if at + 4 <= placed.rodata.count {
        out.append(ZhouyiWordPatch(workOffset: layout.rodataOffset + at, value: (value & p.mask) | (get32(placed.rodata, at) & ~p.mask)))
      } else if at >= placed.rodata.count, at - placed.rodata.count + 4 <= placed.descriptor.count {
        let d = at - placed.rodata.count
        out.append(
          ZhouyiWordPatch(workOffset: layout.descriptorOffset + d, value: (value & p.mask) | (get32(placed.descriptor, d) & ~p.mask)))
      }
    }
    return out
  }
}
