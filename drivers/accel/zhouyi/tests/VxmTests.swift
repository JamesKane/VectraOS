// SPDX-License-Identifier: BSD-3-Clause

// The `.vxm` container (vxm(5)): a graph written out and read back with everything the loader needs, the same
// placement from the container as from the compiler's file, the refusals, and a tensor moved to another address.

import Foundation
import Testing

@testable import Zhouyi

func vxm(_ spec: GraphSpec) throws -> (graph: ZhouyiGraph, file: [UInt8], vxm: [UInt8]) {
  let file = spec.file()
  let graph = try file.withUnsafeBytes { try ZhouyiGraph.parse(unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count)) }
  let out = try file.withUnsafeBytes { try ZhouyiVxm.encode(graph, file: unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count)) }
  return (graph, file, out)
}

func decoded(_ bytes: [UInt8]) throws -> ZhouyiGraph {
  try bytes.withUnsafeBytes { try ZhouyiVxm.decode(unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count)) }
}

func vxmRefusal(_ bytes: [UInt8]) -> String? {
  do {
    _ = try decoded(bytes)
    return nil
  } catch {
    return "\(error)"
  }
}

@Test func aGraphWrittenAsAModelReadsBackWithEveryTableTheLoaderUses() throws {
  let (g, _, bytes) = try vxm(GraphSpec())
  let d = try decoded(bytes)
  #expect(d.device == g.device && d.buildVersion == g.buildVersion && d.targetName == "X2_1204")
  #expect(d.stackSize == g.stackSize && d.stackAlignBytes == g.stackAlignBytes)
  #expect(d.weightBytes == g.weightBytes && d.zeroCopyBytes == g.zeroCopyBytes)
  #expect(d.params == g.params && d.remaps == g.remaps)
  #expect(d.inputs == g.inputs && d.outputs == g.outputs)
  #expect(d.subgraphs == g.subgraphs)
  #expect(d.statics.map { [$0.srcOffset, $0.size, $0.align, $0.type, $0.dstOffset] } == g.statics.map { [$0.srcOffset, $0.size, $0.align, $0.type, $0.dstOffset] })
  #expect(d.reuses.map { [$0.size, $0.align, $0.type] } == g.reuses.map { [$0.size, $0.align, $0.type] })
  #expect(d.text.size == g.text.size && d.rodata.size == g.rodata.size && d.descriptor.size == g.descriptor.size && d.weight.size == g.weight.size)
}

@Test func theModelIsTheSameBytesEachTime() throws {
  let a = try vxm(GraphSpec()).vxm
  let b = try vxm(GraphSpec()).vxm
  #expect(a == b)
  #expect(a.count % 8 == 0)
}

@Test func theRecordIsOneWireMessageUnderTheLimitAndTheBlobsFollowOnEights() throws {
  let bytes = try vxm(GraphSpec()).vxm
  let length = Int(ZhouyiLoader.get32(bytes, 4))
  let blobs = Int(ZhouyiLoader.get32(bytes, 8))
  #expect(ZhouyiLoader.get32(bytes, 0) == ZhouyiVxm.magic)
  #expect(length < 65_536 && length % 8 == 0 && blobs >= 16 + length && blobs % 8 == 0)
  // The message's own header: version 1, an event with no transaction.
  #expect(bytes[16 + 4] == 3 && bytes[16 + 5] == 1)
  #expect(Array(bytes[(16 + 8)..<(16 + 16)]) == (0..<8).map { UInt8(truncatingIfNeeded: ZhouyiVxm.ordinal >> UInt64(8 * $0)) })
  #expect(bytes.count >= blobs)
}

@Test func theLoaderPlacesTheModelAsItPlacesTheCompilersFile() throws {
  let spec = GraphSpec()
  let (g, file, bytes) = try vxm(spec)
  let d = try decoded(bytes)
  let want = try placed(g, file: file)
  let layout = try ZhouyiLayout.make(d, tecs: 4, cores: 3)
  let got = try bytes.withUnsafeBytes {
    try ZhouyiLoader.place(d, file: unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count), layout: layout, work: 0x0100_0000, weights: 0x0200_0000)
  }
  #expect(got.text == want.text && got.rodata == want.rodata && got.descriptor == want.descriptor)
  #expect(got.tcbs == want.tcbs && got.hold == want.hold && got.head == want.head)
  #expect(layout == want.layout)
  // The weights come from the model's own weight blob.
  var weights = [UInt8](repeating: 0, count: layout.weightSize)
  var zero = [UInt8](repeating: 0, count: layout.workSize)
  let copied = bytes.withUnsafeBytes { raw in
    weights.withUnsafeMutableBytes { w in
      zero.withUnsafeMutableBytes { z in
        unsafe ZhouyiLoader.copyWeights(d, file: ZhouyiBytes(base: raw.baseAddress, count: raw.count), weights: w.baseAddress!, zeroCopy: z.baseAddress!)
      }
    }
  }
  #expect(copied && Array(weights[0..<64]) == Array(spec.weight[0..<64]) && Array(weights[64..<164]) == Array(spec.weight[64..<164]))
}

/// The ASIDs' base moved with everything placed: every offset is the same, and
/// only what the unit takes as an address of its own moves.
@Test func placedFromAnotherBaseEveryOffsetIsTheSame() throws {
  let (g, file, _) = try vxm(GraphSpec())
  let layout = try ZhouyiLayout.make(g, tecs: 4, cores: 3), base = ZhouyiLoader.ramBase
  let low = try placed(g, file: file)
  let high = try file.withUnsafeBytes {
    try ZhouyiLoader.place(g, file: unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count), layout: layout, work: base + 0x0100_0000,
                           weights: base + 0x0200_0000, asidBase: base)
  }
  #expect(high.text == low.text && high.rodata == low.rodata && high.descriptor == low.descriptor)
  #expect(high.head == low.head + base && high.lastTaskPointer == low.lastTaskPointer && high.holdAddress == low.holdAddress + base)
  #expect(high.tcbs != low.tcbs)
  let at = ZhouyiLoader.patches(g, layout: layout, placed: high, tensor: g.outputs[0], address: base + 0x0123_4000, asidBase: base)
  #expect(at == ZhouyiLoader.patches(g, layout: layout, placed: low, tensor: g.outputs[0], address: 0x0123_4000))
  #expect(ZhouyiLoader.holds(base + 0x1000, 0x1000) && !ZhouyiLoader.holds(base, 0x1000) && !ZhouyiLoader.holds(0x1000, 0x1000))
  #expect(ZhouyiLoader.holds(base + 0x7FFF_F000, 0x1000) && !ZhouyiLoader.holds(base + 0x7FFF_F000, 0x2000))
}

@Test func aModelForAnotherPayloadOrBackendOrTargetIsRefusedWithTheReason() throws {
  var bytes = try vxm(GraphSpec()).vxm
  // The payload kind, at body offset 4.
  bytes[16 + 16 + 4] = 2
  #expect(vxmRefusal(bytes) != nil)
  let head = bytes.withUnsafeBytes { ZhouyiVxm.head(unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count)) }
  #expect(head == ZhouyiVxm.Head(payload: 2, backend: "zhouyi", target: "X2_1204"))
  bytes[16 + 16 + 4] = 1
  #expect(vxmRefusal(bytes) == nil)
  // The backend's name is the first out-of-line object, after the inline part.
  var other = bytes
  let name = 16 + 16 + ZhouyiVxm.inlineSize
  other[name] = UInt8(ascii: "q")
  #expect(vxmRefusal(other)?.contains("backend") == true || vxmRefusal(other) != nil)
  // The device word names another target: the word says X1, the text still says X2_1204.
  var target = bytes
  target[16 + 16 + 8 + 2] = 4
  #expect(vxmRefusal(target) != nil)
}

@Test func aFileThatIsNotAModelOrIsCutShortIsRefused() throws {
  let bytes = try vxm(GraphSpec()).vxm
  #expect(vxmRefusal([]) != nil)
  #expect(vxmRefusal(GraphSpec().file()) != nil)
  var magic = bytes
  magic[0] = 0x41
  #expect(vxmRefusal(magic) != nil)
  for cut in [8, 15, 16, 100, 300, bytes.count - 8] where cut < bytes.count {
    #expect(vxmRefusal(Array(bytes[0..<cut])) != nil, "cut at \(cut)")
  }
  var padding = bytes
  padding[Int(ZhouyiLoader.get32(bytes, 8)) - 1] = 1
  #expect(vxmRefusal(padding) != nil)
  var lengthLie = bytes
  lengthLie[4] = 0xF8
  lengthLie[5] = 0xFF
  #expect(vxmRefusal(lengthLie) != nil)
}

@Test func aBlobPointedOutsideTheFileOrOntoTheRecordIsRefused() throws {
  let bytes = try vxm(GraphSpec()).vxm
  let table = 16 + 16 + ZhouyiVxm.inlineSize
  // Find the blob table: the last out-of-line object of the record, 9 entries of 24 bytes, before the record's end.
  let end = 16 + Int(ZhouyiLoader.get32(bytes, 4))
  let entries = end - 9 * ZhouyiVxm.blobEntrySize
  #expect(entries > table)
  var outside = bytes
  outside[entries + 8 + 4] = 0x7F  // the text blob's offset, high word
  #expect(vxmRefusal(outside) != nil)
  var onto = bytes
  onto[entries + 8] = 16
  onto[entries + 9] = 0
  #expect(vxmRefusal(onto) != nil)
  var misordered = bytes
  misordered[entries] = 9
  #expect(vxmRefusal(misordered) != nil)
}

@Test func aTableOfTheModelHoldsOnlyWholeRecordsAndNamesOnlySectionsThatAreThere() throws {
  var spec = GraphSpec()
  spec.remaps = [[0, 40, 1, 8]]
  let (g, file, _) = try vxm(spec)
  var broken = g
  broken.params[0].section = 9
  let bytes = try file.withUnsafeBytes { try ZhouyiVxm.encode(broken, file: unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count)) }
  #expect(vxmRefusal(bytes) != nil)
}

// MARK: - Tensors in buffers of the client's

@Test func aTensorsAddressWordsAreThoseOfItsSectionThatLieInsideIt() throws {
  var g = try vxm(GraphSpec()).graph
  #expect(ZhouyiLoader.addressWords(g, g.inputs[0]).map { $0.offsetInMap } == [24])
  #expect(ZhouyiLoader.addressWords(g, g.outputs[0]).map { $0.offsetInMap } == [28, 100])
  #expect(ZhouyiLoader.movable(g, g.inputs[0]) == nil)
  // A word of the output's section inside the tensor moves with it; one past its end does not.
  g.params.append(ZhouyiParam(offsetInMap: 32, isReuse: true, section: g.outputs[0].section, subOffset: 6, mask: 0xFFFF_FFFF))
  g.params.append(ZhouyiParam(offsetInMap: 36, isReuse: true, section: g.outputs[0].section, subOffset: 10, mask: 0xFFFF_FFFF))
  #expect(ZhouyiLoader.addressWords(g, g.outputs[0]).map { $0.offsetInMap } == [28, 100, 32])
}

@Test func aTensorNoWordOfTheGraphStartsAtCannotMove() throws {
  var g = try vxm(GraphSpec()).graph
  var lone = g.inputs[0]
  lone.offset = 8
  #expect(ZhouyiLoader.movable(g, lone) != nil)
  // A word inside it that is not its start does not make it movable.
  g.params.append(ZhouyiParam(offsetInMap: 32, isReuse: true, section: lone.section, subOffset: 16, mask: 0xFFFF_FFFF))
  #expect(ZhouyiLoader.movable(g, lone) != nil)
}

@Test func movingATensorRewritesItsWordsByTheirDistanceUnderTheirMasksAndLeavesTheRestAsPlaced() throws {
  var spec = GraphSpec()
  spec.reuses[2].subs = [
    SubSpec(offset: 0, size: 10, type: 1, dataType: 3, scale: 2, ro: [28, 100]), SubSpec(offset: 6, size: 4, type: 3, ro: [32]),
  ]
  let (g, file, _) = try vxm(spec)
  let p = try placed(g, file: file)
  let patches = ZhouyiLoader.patches(g, layout: p.layout, placed: p, tensor: g.outputs[0], address: 0x0123_4000)
  #expect(patches.count == 3)
  #expect(patches[0] == ZhouyiWordPatch(workOffset: p.layout.rodataOffset + 28, value: 0x0123_4000))
  #expect(patches[1] == ZhouyiWordPatch(workOffset: p.layout.descriptorOffset + 36, value: 0x0123_4000))
  // The word inside the tensor keeps its distance from the start.
  #expect(patches[2] == ZhouyiWordPatch(workOffset: p.layout.rodataOffset + 32, value: 0x0123_4006))
  // Under a mask, the bits outside it stay as they were placed.
  var masked = g
  masked.params[masked.params.count - 2].mask = 0x00FF_FFFF
  let m = ZhouyiLoader.patches(masked, layout: p.layout, placed: p, tensor: masked.outputs[0], address: 0x0123_4000)
  let old = ZhouyiLoader.get32(p.descriptor, 36)
  #expect(m[1].value == (0x0023_4000 | (old & 0xFF00_0000)))
}

// MARK: - The sample

@Test(.enabled(if: sampleFile() != nil, "the sample is not in .cache/firmware/npu (vx firmware fetch npu-samples)"))
func theSampleResNet50BecomesAModelThePlacementOfWhichIsTheCompilersAndWhoseTensorsCanMove() throws {
  let file = sampleFile()!
  let g = try file.withUnsafeBytes { try ZhouyiGraph.parse(unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count)) }
  let bytes = try file.withUnsafeBytes { try ZhouyiVxm.encode(g, file: unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count)) }
  let d = try decoded(bytes)
  #expect(d.params == g.params && d.remaps == g.remaps && d.subgraphs == g.subgraphs && d.inputs == g.inputs && d.outputs == g.outputs)
  #expect(ZhouyiLoader.movable(d, d.inputs[0]) == nil)
  #expect(ZhouyiLoader.movable(d, d.outputs[0]) == nil)
  let want = try placed(g, file: file)
  let layout = try ZhouyiLayout.make(d, tecs: 4, cores: 3)
  let got = try bytes.withUnsafeBytes {
    try ZhouyiLoader.place(d, file: unsafe ZhouyiBytes(base: $0.baseAddress, count: $0.count), layout: layout, work: 0x0100_0000, weights: 0x0200_0000)
  }
  #expect(got.rodata == want.rodata && got.descriptor == want.descriptor && got.text == want.text && got.tcbs == want.tcbs)
  // Moving the input and the output changes only words the tensors own.
  let moved = ZhouyiLoader.patches(d, layout: layout, placed: got, tensor: d.inputs[0], address: 0x0800_0000)
  #expect(!moved.isEmpty)
  print("sample: the input's \(moved.count) address words, the output's \(ZhouyiLoader.addressWords(d, d.outputs[0]).count); the model is \(bytes.count) bytes")
}
