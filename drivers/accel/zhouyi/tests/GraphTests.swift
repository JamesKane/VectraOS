// SPDX-License-Identifier: BSD-3-Clause

// The compiled graph's reader and the loader (zhouyi(3)): a small graph built here byte for byte as the compiler
// lays one out (an ELF whose `.note.aipu` holds the notes), read back, refused where the vendor's loader refuses it,
// placed in memory and chained. The real sample, when it has been fetched (`vx npu-samples fetch`), is read too.

import Foundation
import Testing

@testable import Zhouyi

// MARK: - A graph built the way the compiler lays one out

func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> UInt32(8 * $0)) } }
func le16(_ v: UInt16) -> [UInt8] { [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)] }
func words(_ ws: [UInt32]) -> [UInt8] { ws.flatMap { le32($0) } }

struct SubSpec {
  var offset: UInt32
  var size: UInt32
  var type: UInt32
  var id: UInt32 = 0
  var dataType: UInt32 = 0
  var scale: Float = 1
  var zeroPoint: Int32 = 0
  var mask: UInt32 = 0xFFFF_FFFF
  var ro: [UInt32] = []

  var bytes: [UInt8] {
    words([offset, size, type, id, dataType, scale.bitPattern, UInt32(bitPattern: zeroPoint), 0, 0, 0, mask, UInt32(ro.count)]) + words(ro)
  }
}

struct GraphSpec {
  var text = [UInt8](repeating: 0xAB, count: 256)
  var rodata = [UInt8](repeating: 0x11, count: 64)
  var descriptor = [UInt8](repeating: 0x22, count: 96)
  var weight = (0..<256).map { UInt8($0) }
  var device: UInt32 = 5 << 16 | 1204
  var machine: UInt16 = 0x29A
  var segmentMMU: UInt32 = 0
  var fmLists: UInt32 = 1
  var stack: UInt32 = 5000
  var stackAlign: UInt32 = 16
  var statics: [(src: UInt32, size: UInt32, align: UInt32, subs: [SubSpec])] = [
    (0, 64, 32, [SubSpec(offset: 0, size: 64, type: 4, ro: [8])]),
    (64, 100, 32, [SubSpec(offset: 4, size: 96, type: 4, mask: 0x00FF_FFFF, ro: [12])]),
  ]
  var reuses: [(size: UInt32, align: UInt32, type: UInt32, subs: [SubSpec])] = [
    (9000, 4096, 0, [SubSpec(offset: 0, size: 100, type: 3, ro: [16]), SubSpec(offset: 4096, size: 100, type: 3, ro: [20])]),
    (48, 32, 0, [SubSpec(offset: 0, size: 48, type: 0, dataType: 3, scale: 4.5, ro: [24])]),
    (10, 32, 0, [SubSpec(offset: 0, size: 10, type: 1, dataType: 3, scale: 2, ro: [28, 100])]),
  ]
  /// (text offset, rodata offset, rodata size, descriptor offset, descriptor size, precursors, private data size)
  var subgraphs: [(text: UInt32, ro: UInt32, rosz: UInt32, dcr: UInt32, dcrsz: UInt32, prec: Int32, priv: UInt32)] = [
    (0, 0, 32, 0, 32, 0, 1024), (64, 32, 32, 32, 32, -1, 1024), (128, 0, 32, 64, 32, 0, 1024),
  ]
  var privateBuffers: Int32 = 0
  var remaps: [[UInt32]] = [[0, 40, 1, 8], [1, 4, 0, 16], [0, 44, 2, 0]]
  var skipNote: String?
  var constants: [UInt8]?

  func note(_ name: String, _ desc: [UInt8]) -> [UInt8] {
    let n = Array(name.utf8) + [0]
    var out = words([UInt32(n.count), UInt32(desc.count), 1]) + n
    while out.count % 4 != 0 { out.append(0) }
    out += desc
    while out.count % 4 != 0 { out.append(0) }
    return out
  }

  var subgraphNote: [UInt8] {
    var out = words([UInt32(subgraphs.count)])
    for (i, s) in subgraphs.enumerated() {
      out += words([UInt32(i), 0, s.text, 0, s.ro, s.rosz, s.dcr, s.dcrsz, 1024, 0, s.priv, 196, 0, 0, UInt32(bitPattern: s.prec)])
      out += words([UInt32(bitPattern: privateBuffers)])
    }
    return out
  }

  var fmNote: [UInt8] {
    var out = words([0, 0, fmLists]) + words([stack, stackAlign, UInt32(statics.count), UInt32(reuses.count)])
    for s in statics {
      out += words([s.src, s.size, s.align, UInt32(s.subs.count)])
      for sub in s.subs { out += sub.bytes }
    }
    for r in reuses {
      out += words([r.size, r.align, r.type, UInt32(r.subs.count)])
      for sub in r.subs { out += sub.bytes }
    }
    return out
  }

  func file(wrapped: Bool = true) -> [UInt8] {
    var notes: [(String, [UInt8])] = [
      ("rodata", rodata), ("desc", descriptor), ("weight", weight), ("segmmu", words([segmentMMU])), ("fmlist", fmNote),
      ("remap", words([UInt32(remaps.count)]) + remaps.flatMap { words($0) }), ("subgraphs", subgraphNote),
      ("compilermsg", words([0x0101_0000, 0x0D4F_0106, device, 16, 0, 0, 0, 0, 0, 0, 0, 0])),
      ("gmconfig", words([1, 2] + [UInt32](repeating: 0, count: 12))),
    ]
    if let skipNote { notes.removeAll { $0.0 == skipNote } }
    let noteBytes = notes.flatMap { note($0.0, $0.1) }
    let names = Array(".text\0.comment\0.shstrtab\0.note.aipu\0".utf8) + (constants == nil ? [] : Array(".rodata\0".utf8))
    let strtab = [0] + names
    func nameOffset(_ s: String) -> UInt32 {
      let target = Array((s + "\0").utf8)
      for i in 1..<strtab.count where Array(strtab[i..<min(strtab.count, i + target.count)]) == target { return UInt32(i) }
      return 0
    }
    // Layout: header, then the section bodies, then the section headers.
    var body: [UInt8] = []
    var headers: [[UInt8]] = [[UInt8](repeating: 0, count: 40)]
    let base = 52
    func add(_ name: String, type: UInt32, _ bytes: [UInt8]) {
      let offset = base + body.count
      body += bytes
      while body.count % 4 != 0 { body.append(0) }
      headers.append(words([nameOffset(name), type, 0, 0, UInt32(offset), UInt32(bytes.count), 0, 0, 1, 0]))
    }
    add(".text", type: 1, text)
    add(".comment", type: 1, Array("target:X2_1204MP3;".utf8))
    add(".shstrtab", type: 3, strtab)
    add(".note.aipu", type: 7, noteBytes)
    if let constants { add(".rodata", type: 1, constants) }
    let shoff = base + body.count
    var elf = [0x7F, 0x45, 0x4C, 0x46, 1, 1, 1, 0] + [UInt8](repeating: 0, count: 8)
    elf += le16(2) + le16(machine) + words([1, 0x20000, 0, UInt32(shoff), 0]) + le16(52) + le16(0) + le16(0) + le16(40) + le16(UInt16(headers.count)) + le16(3)
    elf += body + headers.flatMap { $0 }
    if !wrapped { return elf }
    // The compiler runtime's container: some words, then the ELF as a vector, a length before it.
    return words([20, 0, 0, 0, 0]) + [UInt8](repeating: 0x5A, count: 40) + words([UInt32(elf.count)]) + elf + [UInt8](repeating: 0, count: 12)
  }
}

func parse(_ spec: GraphSpec, wrapped: Bool = true) throws -> ZhouyiGraph {
  let bytes = spec.file(wrapped: wrapped)
  return try bytes.withUnsafeBytes { raw in
    try ZhouyiGraph.parse(unsafe ZhouyiBytes(base: raw.baseAddress, count: raw.count))
  }
}

func refusal(_ spec: GraphSpec) -> String? {
  do {
    _ = try parse(spec)
    return nil
  } catch let e as ZhouyiGraphError {
    return e.description
  } catch {
    return "other"
  }
}

// MARK: - Reading

@Test func aGraphFileIsReadInsideItsContainerOrBare() throws {
  let wrapped = try parse(GraphSpec())
  let bare = try parse(GraphSpec(), wrapped: false)
  #expect(wrapped.subgraphs.count == 3 && bare.subgraphs.count == 3)
  #expect(wrapped.text.size == 256 && wrapped.rodata.size == 64 && wrapped.descriptor.size == 96 && wrapped.weight.size == 256)
  #expect(wrapped.text.offset == bare.text.offset + 20 + 40 + 4)
  #expect(wrapped.targetName == "X2_1204")
}

@Test func theSectionsAndTheirParametersAreRead() throws {
  let g = try parse(GraphSpec())
  #expect(g.stackSize == 5000 && g.stackAlignBytes == 16)
  #expect(g.statics.count == 2 && g.reuses.count == 3)
  #expect(g.statics[0].dstOffset == 0 && g.statics[1].dstOffset == 64 && g.weightBytes == 164)
  #expect(g.params.count == 7)
  #expect(g.params[1] == ZhouyiParam(offsetInMap: 12, isReuse: false, section: 1, subOffset: 4, mask: 0x00FF_FFFF))
  #expect(g.params[6] == ZhouyiParam(offsetInMap: 100, isReuse: true, section: 2, subOffset: 0, mask: 0xFFFF_FFFF))
  #expect(g.remaps.count == 3 && g.remaps[0] == ZhouyiRemap(type: 0, entryOffset: 40, nextType: 1, nextOffset: 8))
}

@Test func theInputsAndOutputsCarryTheirShapeTypeAndQuantisation() throws {
  let g = try parse(GraphSpec())
  #expect(g.inputs.count == 1 && g.outputs.count == 1)
  #expect(g.inputs[0].size == 48 && g.inputs[0].section == 1 && g.inputs[0].dataTypeName == "s8")
  #expect(g.inputs[0].scale == 4.5 && g.inputs[0].zeroPoint == 0)
  #expect(g.outputs[0].section == 2 && g.outputs[0].scale == 2)
}

@Test func theSubgraphsKeepTheirDependencies() throws {
  let g = try parse(GraphSpec())
  #expect(g.subgraphs.map { $0.precursors } == [0, -1, 0])
  #expect(g.subgraphs[1].textOffset == 64 && g.subgraphs[1].rodataOffset == 32 && g.subgraphs[2].privateDataSize == 1024)
}

@Test func aStaticSectionTakesItsTypeFromTheLastSubSectionReadEvenOneOfAnEarlierSection() throws {
  var s = GraphSpec()
  s.statics[1].subs = []
  let g = try parse(s)
  #expect(g.statics[1].type == 4)
  s.statics[0].subs = [SubSpec(offset: 0, size: 64, type: 15, ro: [8])]
  s.statics[1].subs = []
  let z = try parse(s)
  // The second has no sub-section, so it is a zero-copy constant like the first: its place is in that buffer.
  #expect(z.statics[0].type == 15 && z.statics[1].type == 15 && z.zeroCopyBytes == 164 && z.weightBytes == 0)
}

// MARK: - Refusals

@Test func aFileThatIsNotAGraphIsRefusedForTheVendorsReasons() {
  var s = GraphSpec()
  s.machine = 0x28
  #expect(refusal(s) == "ELF e_machine is invalid (not an Arm China NPU program)")
  s = GraphSpec()
  s.skipNote = "subgraphs"
  #expect(refusal(s) == "the subgraph or feature map list note is missing")
  s = GraphSpec()
  s.skipNote = "compilermsg"
  #expect(refusal(s)?.hasPrefix("no compiler message note") == true)
  let junk = [UInt8](repeating: 7, count: 300)
  junk.withUnsafeBytes { raw in
    #expect(throws: ZhouyiGraphError.self) { try ZhouyiGraph.parse(unsafe ZhouyiBytes(base: raw.baseAddress, count: raw.count)) }
  }
}

@Test func aGraphForAnotherTargetIsNotFound() {
  var s = GraphSpec()
  s.device = 6 << 16 | 1304
  #expect(refusal(s) == "target X3_1304 is not found (this unit is X2_1204)")
  s.device = 5 << 16 | 1002
  #expect(refusal(s) == "target X2_1002 is not found (this unit is X2_1204)")
  s.device = 1 << 28 | 5 << 16 | 1204
  #expect(refusal(s) == "target X2P_1204 is not found (this unit is X2_1204)")
}

@Test func whatThisLoaderDoesNotRunIsSaidSo() {
  var s = GraphSpec()
  s.privateBuffers = 1
  #expect(refusal(s)?.contains("private buffers") == true)
  s = GraphSpec()
  s.fmLists = 2
  #expect(refusal(s) == "2 feature map lists: only a graph with one is run")
  s = GraphSpec()
  s.segmentMMU = 1
  #expect(refusal(s)?.contains("segment MMU") == true)
  s = GraphSpec()
  s.constants = [1, 2, 3, 4]
  #expect(refusal(s)?.contains("constant data") == true)
  s = GraphSpec()
  s.subgraphs[0].prec = -2
  #expect(refusal(s)?.contains("dependency") == true)
}

@Test func recordsThatRunPastTheirNoteOrOutsideTheirBuffersAreRefused() {
  var s = GraphSpec()
  s.statics[0].subs[0].ro = [10_000]
  #expect(refusal(s)?.contains("outside the rodata and descriptor") == true)
  s = GraphSpec()
  s.statics[1].src = 200
  #expect(refusal(s) == "a static section lies outside the weight note")
  s = GraphSpec()
  s.reuses[1].subs[0].size = 4_000
  #expect(refusal(s) == "a tensor lies outside its section")
  s = GraphSpec()
  s.reuses[0].subs[0].ro = [0xFFFF_FFFF, 0xFFFF_FFFF]
  #expect(refusal(s) != nil)
  s = GraphSpec()
  s.subgraphs[2].rosz = 1_000
  #expect(refusal(s) == "subgraph 2 refers outside the text or rodata")
  s = GraphSpec()
  s.stack = 0
  #expect(refusal(s) == "the BSS header is invalid")
}

@Test func aTruncatedFileIsRefusedNotRead() {
  let full = GraphSpec().file()
  for cut in [10, 100, 300, full.count - 200, full.count - 60] {
    let part = Array(full[0..<cut])
    part.withUnsafeBytes { raw in
      #expect(throws: ZhouyiGraphError.self) { try ZhouyiGraph.parse(unsafe ZhouyiBytes(base: raw.baseAddress, count: raw.count)) }
    }
  }
}

// MARK: - The layout

@Test func groupsAfterAnAllPrecursorsGroupReuseTheStacksOfThoseBefore() throws {
  // The sample's shape: eight groups, dependencies 0 -1 0 0 -1 0 0 -1, which come to three sets.
  var s = GraphSpec()
  let prec: [Int32] = [0, -1, 0, 0, -1, 0, 0, -1]
  s.subgraphs = prec.enumerated().map { (UInt32($0.offset * 16), 0, 32, 0, 32, $0.element, 1024) }
  let g = try parse(s)
  let l = try ZhouyiLayout.make(g, tecs: 4, cores: 3)
  #expect(l.setOfGroup == [0, 0, 1, 2, 0, 1, 2, 0] && l.sets == 3)
  #expect(l.tcbCount == 1 + 2 + 8 * 4)
  #expect(l.stackStride == 8192 && l.privateStrides == [4096, 4096, 4096])
  #expect(l.taskIndex(group: 7, task: 3) == l.tcbCount - 1)
}

@Test func theBuffersFollowEachOtherOnPagesWithinTheWorkRegion() throws {
  let g = try parse(GraphSpec())
  let l = try ZhouyiLayout.make(g, tecs: 4, cores: 3)
  var ends = [l.textOffset, l.rodataOffset, l.descriptorOffset, l.tcbOffset, l.holdOffset, l.printfOffset, l.stackOffset, l.privateOffset]
  ends += l.reuseOffsets
  #expect(ends == ends.sorted() && Set(ends).count == ends.count)
  #expect(ends.allSatisfy { $0 % 4096 == 0 })
  #expect(l.reuseOffsets == [l.reuseOffset, l.reuseOffset + 12288, l.reuseOffset + 16384])
  #expect(l.workSize > l.zeroCopyOffset && l.workSize % 4096 == 0 && l.weightSize == 4096)
  // One set for the three groups (the second waits for all before it): 1 and 3 each take one, 2 reuses 1's.
  #expect(l.sets == 2 && l.setOfGroup == [0, 0, 1])
}

// MARK: - Placing

func placed(_ g: ZhouyiGraph, file: [UInt8], work: UInt64 = 0x0100_0000, weights: UInt64 = 0x0200_0000) throws -> ZhouyiPlaced {
  let l = try ZhouyiLayout.make(g, tecs: 4, cores: 3)
  return try file.withUnsafeBytes { raw in
    try ZhouyiLoader.place(g, file: unsafe ZhouyiBytes(base: raw.baseAddress, count: raw.count), layout: l, work: work, weights: weights)
  }
}

@Test func everyParameterBecomesItsBuffersAddressPlusTheSubSectionOffsetUnderItsMask() throws {
  let spec = GraphSpec()
  let g = try parse(spec)
  let p = try placed(g, file: spec.file())
  let l = p.layout
  func ro(_ o: Int) -> UInt32 { ZhouyiLoader.get32(p.rodata, o) }
  // Weights: section 0 at the weight base; section 1 at +64, offset 4 in it, under a 24-bit mask.
  #expect(ro(8) == 0x0200_0000)
  #expect(ro(12) == (UInt32(0x0200_0000 + 64 + 4) & 0x00FF_FFFF) | (0x1111_1111 & 0xFF00_0000))
  #expect(ro(16) == UInt32(0x0100_0000 + l.reuseOffsets[0]))
  #expect(ro(20) == UInt32(0x0100_0000 + l.reuseOffsets[0] + 4096))
  #expect(ro(24) == UInt32(0x0100_0000 + l.reuseOffsets[1]))
  #expect(ro(28) == UInt32(0x0100_0000 + l.reuseOffsets[2]))
  // A parameter past the rodata is in the descriptor.
  #expect(ZhouyiLoader.get32(p.descriptor, 100 - 64) == UInt32(0x0100_0000 + l.reuseOffsets[2]))
  #expect(p.patched == g.params.count)
}

@Test func theRemapEntriesPointOneSectionAtAnother() throws {
  let spec = GraphSpec()
  let g = try parse(spec)
  let p = try placed(g, file: spec.file())
  let l = p.layout
  #expect(ZhouyiLoader.get32(p.rodata, 40) == UInt32(0x0100_0000 + l.descriptorOffset + 8))
  #expect(ZhouyiLoader.get32(p.descriptor, 4) == UInt32(0x0100_0000 + l.rodataOffset + 16))
  #expect(ZhouyiLoader.get32(p.rodata, 44) == UInt32(0x0100_0000 + l.textOffset))
  #expect(p.remapped == 3)
}

@Test func aRemapEntryOutsideItsSectionIsRefused() throws {
  var spec = GraphSpec()
  spec.remaps = [[1, 10_000, 0, 0]]
  let g = try parse(spec)
  #expect(throws: ZhouyiGraphError.self) { try placed(g, file: spec.file()) }
}

@Test func theWeightsAreCopiedToTheirSectionsDestinations() throws {
  let spec = GraphSpec()
  let g = try parse(spec)
  let file = spec.file()
  var weights = [UInt8](repeating: 0xEE, count: 256)
  var zero = [UInt8](repeating: 0xEE, count: 256)
  let ok = file.withUnsafeBytes { raw in
    weights.withUnsafeMutableBytes { w in
      zero.withUnsafeMutableBytes { z in
        unsafe ZhouyiLoader.copyWeights(g, file: unsafe ZhouyiBytes(base: raw.baseAddress, count: raw.count), weights: w.baseAddress!, zeroCopy: z.baseAddress!)
      }
    }
  }
  #expect(ok)
  #expect(weights[0..<64] == spec.weight[0..<64] && weights[64..<164] == spec.weight[64..<164] && weights[164] == 0xEE)
  #expect(zero[0] == 0xEE)
}

// MARK: - The chain

func tcb(_ p: ZhouyiPlaced, _ index: Int) -> ZhouyiTCB {
  ZhouyiTCB(bytes: Array(p.tcbs[index * 128..<(index + 1) * 128]))
}

@Test func theChainIsTheInitTCBTheSegmentMMUTCBsAndTheTasksOfEachGroupInOrder() throws {
  let spec = GraphSpec()
  let g = try parse(spec)
  let p = try placed(g, file: spec.file())
  let l = p.layout
  let base: UInt64 = 0x0100_0000 + UInt64(l.tcbOffset)
  #expect(p.head == base && p.tcbs.count == 128 * (1 + 2 + 12))
  let initial = tcb(p, 0)
  #expect(initial.flag == 3 << 16 && initial.next == UInt32(base + 3 * 128))
  #expect(initial.word(20) == 1 << 16)
  #expect(initial.word(48) == 0x60 && initial.word(56) == 0x60 && initial.word(52) == 0 && initial.word(60) == 0)
  #expect(tcb(p, 1).word(24) == 0x31 && tcb(p, 1).word(88) == 0x31 && tcb(p, 2).word(24) == 0x31 && tcb(p, 2).word(88) == 0)
  for i in 0..<12 {
    let t = tcb(p, 3 + i)
    #expect(t.flag & 0xF == 1)
    #expect(t.word(Int(ZhouyiTCB.Field.interrupt)) & 0x3D == 0x3D)
    #expect(t.word(52) != 0)  // sp
    #expect(t.word(108) == UInt32(base + UInt64((3 + i) * 128)))
  }
}

@Test func theLastOfEachGroupEndsTheGroupAndTheLastOfAllTheGridWithTheClusterInterrupt() throws {
  let spec = GraphSpec()
  let g = try parse(spec)
  let p = try placed(g, file: spec.file())
  for grp in 0..<3 {
    for t in 0..<4 {
      let x = tcb(p, 3 + grp * 4 + t)
      let lastOfGroup = t == 3
      #expect((x.flag & 0x40 != 0) == lastOfGroup)
      #expect((x.flag & 0x80 != 0) == (grp == 2 && t == 3))
      #expect((x.word(16) & (1 << 10) != 0) == (grp == 2 && t == 3))
      #expect(x.word(16) & (1 << 9) == 0)
    }
  }
  // The dependency of the second group's first task is "all before it"; the others have none.
  #expect(tcb(p, 3 + 4).flag & 0x30 == 0x20)
  #expect(tcb(p, 3).flag & 0x30 == 0 && tcb(p, 3 + 8).flag & 0x30 == 0 && tcb(p, 3 + 5).flag & 0x30 == 0)
}

@Test func theGroupsRunOnTheCoresInTurnAndEachTasksFieldsAreItsOwn() throws {
  let spec = GraphSpec()
  let g = try parse(spec)
  let p = try placed(g, file: spec.file())
  let l = p.layout
  let work: UInt64 = 0x0100_0000
  for grp in 0..<3 {
    for t in 0..<4 {
      let x = tcb(p, 3 + grp * 4 + t)
      #expect(x.bytes[20] == UInt8(grp % 3))  // group id: the core
      #expect(x.bytes[26] == UInt8(t) && x.bytes[34] == 4 && x.bytes[22] == 1)
      #expect(x.startPC == UInt32(work + UInt64(l.textOffset) + UInt64(g.subgraphs[grp].textOffset)))
      #expect(x.word(56) == UInt32(work + UInt64(l.rodataOffset) + UInt64(g.subgraphs[grp].rodataOffset)))
      let set = l.setOfGroup[grp]
      #expect(x.word(52) == UInt32(work + UInt64(l.stackOffset + (set * 4 + t) * l.stackStride)))
      #expect(x.word(60) == UInt32(work + UInt64(l.privateDataOffset(set: set) + t * 4096)))
      #expect(x.word(68) == UInt32(work + UInt64(l.printfOffset + grp * 4096 + t * 1024)))
    }
  }
}

@Test func twoGroupsOfOneSetNeverShareAStackWithinTheSetAndSetsDoNotOverlap() throws {
  var spec = GraphSpec()
  spec.subgraphs = (0..<8).map { (UInt32($0 * 16), 0, 32, 0, 32, [0, -1, 0, 0, -1, 0, 0, -1][$0], 1024) }
  let g = try parse(spec)
  let p = try placed(g, file: spec.file())
  var stacks: [UInt32: Int] = [:]
  for grp in 0..<8 {
    for t in 0..<4 {
      let sp = tcb(p, 3 + grp * 4 + t).word(52)
      if let first = stacks[sp] { #expect(p.layout.setOfGroup[first] == p.layout.setOfGroup[grp]) }
      stacks[sp] = grp
    }
  }
  #expect(stacks.count == 12)
  let sorted = stacks.keys.sorted()
  for i in 1..<sorted.count { #expect(Int(sorted[i] - sorted[i - 1]) >= p.layout.stackStride) }
}

@Test func theHoldTCBEndsTheChainAndCarriesTheStub() throws {
  let spec = GraphSpec()
  let g = try parse(spec)
  let p = try placed(g, file: spec.file())
  let last = tcb(p, p.layout.tcbCount - 1)
  let hold = ZhouyiTCB(bytes: Array(p.hold[0..<128]))
  #expect(last.next == UInt32(p.holdAddress))
  #expect(hold.next == 0 && hold.flag == 0x41 && hold.word(16) & (1 << 8) == 0)
  #expect(hold.startPC == UInt32(p.holdAddress) + 256 && hold.tcbPointer == UInt32(p.holdAddress))
  #expect(Array(p.hold[256..<272]) == ZhouyiTCB.stub)
  #expect(p.lastTaskPointer == last.tcbPointer && p.lastTaskAddress == p.head + UInt64(128 * (p.layout.tcbCount - 1)))
  // The hold copies the last task's other words (its group, its stack, the cluster interrupt).
  #expect(hold.word(16) == last.word(16) && hold.word(52) == last.word(52))
}

@Test func aGraphOfOneGroupEndsWithTheCoreInterruptAndNoGridEnd() throws {
  var spec = GraphSpec()
  spec.subgraphs = [(0, 0, 32, 0, 32, -1, 1024)]
  let g = try parse(spec)
  let p = try placed(g, file: spec.file())
  let last = tcb(p, p.layout.tcbCount - 1)
  #expect(last.flag & 0x80 == 0 && last.flag & 0x40 != 0 && last.word(16) & (1 << 9) != 0 && last.word(16) & (1 << 10) != 0)
  #expect(tcb(p, 3).flag & 0x30 == 0)
}

// MARK: - Reading the result

@Test func theTopClassIsTheFirstOfTheGreatestValuesAsTheTypeSays() {
  #expect(ZhouyiLoader.top1([1, 5, 3, 5], dataType: 3)?.index == 1)
  #expect(ZhouyiLoader.top1([0xFF, 0x01, 0x80], dataType: 3)?.index == 1 && ZhouyiLoader.top1([0xFF, 0x01, 0x80], dataType: 3)?.value == 1)
  #expect(ZhouyiLoader.top1([0xFF, 0x01, 0x80], dataType: 2)?.index == 0)
  #expect(ZhouyiLoader.top1([0, 0x80, 5, 0], dataType: 5)?.index == 1)
  #expect(ZhouyiLoader.top1([0, 0x80, 5, 0], dataType: 4)?.index == 0)
  #expect(ZhouyiLoader.top1([1, 2], dataType: 1) == nil)
  #expect(ZhouyiLoader.top1([], dataType: 3) == nil)
}

// MARK: - The sample, where it has been fetched

/// The sample graph in `.cache/firmware/npu/`, where `vx firmware fetch` puts it; nil if it isn't there.
func sampleFile() -> [UInt8]? {
  var url = URL(fileURLWithPath: #filePath)
  for _ in 0..<5 { url.deleteLastPathComponent() }
  url.appendPathComponent(".cache/firmware/npu/resnet_v1_50.cix")
  guard let data = try? Data(contentsOf: url) else { return nil }
  return [UInt8](data)
}

@Test(.enabled(if: sampleFile() != nil, "the sample is not in .cache/firmware/npu (vx firmware fetch npu-samples)"))
func theSampleResNet50IsReadAndPlacedWhenItHasBeenFetched() throws {
  let file = sampleFile()!
  let g = try file.withUnsafeBytes { try ZhouyiGraph.parse(unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count)) }
  #expect(g.targetName == "X2_1204" && g.subgraphs.count == 8 && g.statics.count == 164 && g.reuses.count == 5)
  #expect(g.subgraphs.map { $0.precursors } == [0, -1, 0, 0, -1, 0, 0, -1])
  #expect(g.inputs.count == 1 && g.inputs[0].size == 150_528 && g.inputs[0].dataTypeName == "s8")
  #expect(g.inputs[0].scale == 48.359306 && g.inputs[0].zeroPoint == 0)
  #expect(g.outputs.count == 1 && g.outputs[0].size == 1000 && g.outputs[0].dataTypeName == "s8")
  #expect(g.outputs[0].scale == 5.925253)
  #expect(g.text.size == 49_840 && g.rodata.size == 2816 && g.descriptor.size == 156_928 && g.weight.size == 17_704_672)
  #expect(g.remaps.count == 147)
  let l = try ZhouyiLayout.make(g, tecs: 4, cores: 3)
  #expect(l.setOfGroup == [0, 0, 1, 2, 0, 1, 2, 0] && l.tcbCount == 35)
  let p = try file.withUnsafeBytes {
    try ZhouyiLoader.place(g, file: unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count), layout: l, work: 0x0100_0000, weights: 0x0400_0000)
  }
  #expect(p.patched == g.params.count && p.remapped == 147)
  // Every address the loader wrote is inside the work region or the weight region.
  for r in g.params where r.mask == 0xFFFF_FFFF {
    let at = Int(r.offsetInMap)
    let v = at < p.rodata.count ? ZhouyiLoader.get32(p.rodata, at) : ZhouyiLoader.get32(p.descriptor, at - p.rodata.count)
    let inWork = v >= 0x0100_0000 && UInt64(v) < 0x0100_0000 + UInt64(l.workSize)
    let inWeights = v >= 0x0400_0000 && UInt64(v) < 0x0400_0000 + UInt64(l.weightSize)
    #expect(inWork || inWeights)
  }
}
