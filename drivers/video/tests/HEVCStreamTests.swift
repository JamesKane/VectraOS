// SPDX-License-Identifier: BSD-3-Clause

// The writer of HEVC PCM streams (drivers/video/hevc), checked against a reader written here from the standard's
// syntax and its arithmetic decoder (clause 9.3.4.3): the units, the parameter sets' fields, the slice header, and
// each coding unit's flags and samples, decoded back from the bits, so a stream that the board's decoder takes or
// refuses is known to say what the test means it to. The two probability tables are also checked against the model
// the standard derives them from.

#if canImport(Glibc)
  import Glibc
#elseif canImport(Darwin)
  import Darwin
#endif
import Testing

@testable import VideoStreams

/// The arithmetic decoder of clause 9.3.4.3, reading the bits after a slice header.
struct CabacDecoder {
  var reader: StreamBitReader
  var range = 510
  var offset = 0

  init(_ bytes: [UInt8], from bit: Int) {
    reader = StreamBitReader(bytes)
    reader.position = bit
    start()
  }

  mutating func start() {
    range = 510
    offset = reader.bits(9)
  }

  mutating func renormalise() {
    while range < 256 {
      range <<= 1
      offset = offset << 1 | reader.bit()
    }
  }

  mutating func decode(_ context: inout CabacEncoder.Context) -> Int {
    let lps = Int(CabacEncoder.rangeTabLps[context.state][(range >> 6) & 3])
    range -= lps
    var bin = context.mps
    if offset >= range {
      bin = 1 - context.mps
      offset -= range
      range = lps
      if context.state == 0 { context.mps = 1 - context.mps }
      context.state = Int(CabacEncoder.transIdxLps[context.state])
    } else if context.state < 62 {
      context.state += 1
    }
    renormalise()
    return bin
  }

  /// A terminating bin; after a 1 the decoder has read the flush's last bit (a one) already: it has read as many bits as the encoder wrote, and only the zero bits to the byte are left.
  mutating func decodeTerminate() -> Int {
    range -= 2
    if offset >= range {
      while reader.position % 8 != 0 { #expect(reader.bit() == 0, "zero bits to the byte") }
      return 1
    }
    renormalise()
    return 0
  }
}

@Test func theRangeTableIsTheModelItIsDerivedFrom() {
  // 9.3.4.3: p(state) = 0.5 a^state with a = (0.01875 / 0.5)^(1/63); the range of the less probable symbol in the
  // middle of each quarter of the range 256 to 510 is p times that quarter's middle, rounded.
  let alpha = pow(0.01875 / 0.5, 1.0 / 63.0)
  let middles = [288.0, 352.0, 416.0, 480.0]
  #expect(CabacEncoder.rangeTabLps.count == 64)
  for state in 0..<63 {
    for q in 0..<4 {
      let model = 0.5 * pow(alpha, Double(state)) * middles[q]
      let table = Double(CabacEncoder.rangeTabLps[state][q])
      // The range of the less probable symbol is at most half the range: the first states' first quarter is held at 128.
      let held = table == 128 && model > 128
      #expect(held || abs(table - model) <= 1.8, "state \(state) quarter \(q): \(table) against \(model)")
    }
  }
  #expect(CabacEncoder.rangeTabLps[63] == [2, 2, 2, 2])
}

@Test func theLpsTransitionsAreTheModelItIsDerivedFrom() {
  // After a less probable symbol the estimate becomes p' = a p + (1 - a) (after a more probable one, a p, the next
  // state), and the state is the nearest one.
  let alpha = pow(0.01875 / 0.5, 1.0 / 63.0)
  #expect(CabacEncoder.transIdxLps.count == 64)
  func nearest(_ p: Double) -> Int {
    var best = 0
    var error = 10.0
    for s in 0..<63 {
      let e = abs(0.5 * pow(alpha, Double(s)) - p)
      if e < error {
        error = e
        best = s
      }
    }
    return best
  }
  for s in 0..<63 {
    let p = 0.5 * pow(alpha, Double(s))
    let model = nearest(alpha * p + (1 - alpha))
    let table = Int(CabacEncoder.transIdxLps[s])
    #expect(abs(model - table) <= 1, "state \(s): the table says \(table), the model \(model)")
  }
  #expect(CabacEncoder.transIdxLps[0] == 0 && CabacEncoder.transIdxLps[62] == 38 && CabacEncoder.transIdxLps[63] == 63)
  // A likelier state's successor is no less likely than a less likely state's, and none goes up.
  for s in 0..<63 { #expect(Int(CabacEncoder.transIdxLps[s]) <= s) }
  for s in 1..<63 { #expect(CabacEncoder.transIdxLps[s] >= CabacEncoder.transIdxLps[s - 1]) }
}

@Test func aContextStartsWhereTheStandardsFormulaPutsIt() {
  // 154 at QP 26: slope 9 (m = 0), offset 10 (n = 64): preCtxState 64, the more probable symbol 1 in state 0.
  let c = CabacEncoder.Context(initValue: 154, qp: 26)
  #expect(c.mps == 1 && c.state == 0)
  // 184: slope 11 (m = 10), offset 8 (n = 48): (10 * 26 >> 4) + 48 = 64: the same.
  let d = CabacEncoder.Context(initValue: 184, qp: 26)
  #expect(d.mps == 1 && d.state == 0)
  // 197: slope 12 (m = 15), offset 5 (n = 24): (15 * 26 >> 4) + 24 = 48: the less probable symbol 0, state 63 - 48 = 15.
  let e = CabacEncoder.Context(initValue: 197, qp: 26)
  #expect(e.mps == 0 && e.state == 15)
}

@Test func theCabacEncoderAndDecoderAgreeOnAnyBinsAndTerminations() {
  var seed: UInt32 = 12345
  func next() -> Int {
    seed = seed &* 1_664_525 &+ 1_013_904_223
    return Int(seed >> 16)
  }
  struct Op {
    var context: Int
    var bin: Int
    var terminate: Bool
  }
  var ops: [Op] = []
  for _ in 0..<4000 {
    let c = next() % 3
    // Skewed bins, so the states move.
    ops.append(Op(context: c, bin: next() % 7 == 0 ? 1 - c % 2 : c % 2, terminate: next() % 50 == 0))
  }
  func fresh() -> [CabacEncoder.Context] {
    [CabacEncoder.Context(initValue: 197, qp: 26), CabacEncoder.Context(initValue: 154, qp: 26), CabacEncoder.Context(initValue: 111, qp: 26)]
  }
  var enc = CabacEncoder()
  var ctx = fresh()
  for op in ops {
    enc.encode(op.bin, &ctx[op.context])
    if op.terminate { enc.encodeTerminate(0) }
  }
  enc.encodeTerminate(1)
  enc.alignZero()
  var dec = CabacDecoder(enc.out.bytes, from: 0)
  var dctx = fresh()
  var wrong = 0
  for op in ops {
    if dec.decode(&dctx[op.context]) != op.bin { wrong += 1 }
    if op.terminate && dec.decodeTerminate() != 0 { wrong += 1 }
  }
  #expect(dec.decodeTerminate() == 1)
  #expect(wrong == 0)
  #expect(ctx == dctx)
}

/// What the reader finds in a stream.
struct ReadStream {
  var width = 0
  var height = 0
  /// Each picture as nv12, in decoding order.
  var pictures: [[UInt8]] = []
  var types: [Int] = []
  var kinds: [Int] = []
}

/// Reads the pictures of a stream the writer made: the sequence parameter set for the size, then each slice's coding
/// units by the arithmetic decoder, rebuilding each picture as a decoder does (skipped units copy the picture
/// before).
func readHEVC(_ stream: [UInt8]) -> ReadStream? {
  var out = ReadStream()
  var luma: [UInt8] = [], cb: [UInt8] = [], cr: [UInt8] = []
  let skipInit = [197, 185, 201]
  for u in HEVCAnalysis.split(stream) {
    out.types.append(u.type)
    if u.type == 33 {
      guard let sps = HEVCAnalysis.parseSPS(u.rbsp), sps.log2CodingTreeBlock == 4 else { return nil }
      out.width = sps.width
      out.height = sps.height
      luma = [UInt8](repeating: 0, count: sps.width * sps.height)
      cb = [UInt8](repeating: 0, count: sps.width * sps.height / 4)
      cr = cb
    }
    guard u.isSlice, !luma.isEmpty else { continue }
    var r = StreamBitReader(u.rbsp)
    guard r.bit() == 1 else { return nil }
    if u.isIRAP { _ = r.bit() }
    guard r.ue() == 0 else { return nil }
    let type = r.ue()
    out.kinds.append(type)
    if !u.isIRAP {
      _ = r.bits(4)  // the order count
      guard r.bit() == 1 else { return nil }  // the set from the SPS
      guard r.bit() == 0 else { return nil }  // no override of the reference count
      guard r.ue() == 4 else { return nil }  // one merge candidate
    }
    guard r.se() == 0 else { return nil }
    guard r.bit() == 1 else { return nil }
    while r.position % 8 != 0 { guard r.bit() == 0 else { return nil } }
    var dec = CabacDecoder(u.rbsp, from: r.position)
    var skip = [CabacEncoder.Context(initValue: skipInit[0], qp: 26), .init(initValue: skipInit[1], qp: 26), .init(initValue: skipInit[2], qp: 26)]
    var predMode = CabacEncoder.Context(initValue: 149, qp: 26)
    var partMode = CabacEncoder.Context(initValue: type == 2 ? 184 : 154, qp: 26)
    let across = out.width / 16, down = out.height / 16
    var skipped = [Bool](repeating: false, count: across * down)
    var ended = false
    for index in 0..<(across * down) {
      let bx = index % across, by = index / across
      if type != 2 {
        let inc = (bx > 0 && skipped[index - 1] ? 1 : 0) + (by > 0 && skipped[index - across] ? 1 : 0)
        if dec.decode(&skip[inc]) == 1 {
          skipped[index] = true
          ended = dec.decodeTerminate() == 1
          if ended != (index == across * down - 1) { return nil }
          continue
        }
        guard dec.decode(&predMode) == 1 else { return nil }
      }
      guard dec.decode(&partMode) == 1 else { return nil }
      guard dec.decodeTerminate() == 1 else { return nil }
      // The samples, then the arithmetic decoder starts again.
      let base = dec.reader.position / 8
      let bytes = u.rbsp
      guard base + 384 <= bytes.count else { return nil }
      for y in 0..<16 { for x in 0..<16 { luma[(by * 16 + y) * out.width + bx * 16 + x] = bytes[base + y * 16 + x] } }
      for y in 0..<8 {
        for x in 0..<8 {
          cb[(by * 8 + y) * (out.width / 2) + bx * 8 + x] = bytes[base + 256 + y * 8 + x]
          cr[(by * 8 + y) * (out.width / 2) + bx * 8 + x] = bytes[base + 320 + y * 8 + x]
        }
      }
      dec.reader.position = (base + 384) * 8
      dec.start()
      ended = dec.decodeTerminate() == 1
      if ended != (index == across * down - 1) { return nil }
    }
    guard ended else { return nil }
    var nv12 = luma
    for i in 0..<cb.count {
      nv12.append(cb[i])
      nv12.append(cr[i])
    }
    out.pictures.append(nv12)
  }
  return out
}

/// A stream of a pattern's access units, each with its length, and what it must decode to.
func hevcStream(_ pattern: String, width: Int, height: Int) -> (units: [[UInt8]], wanted: [[UInt8]])? {
  guard let coded = PCMStream.codedFrames(pattern, width: width, height: height) else { return nil }
  var units: [[UInt8]] = []
  for (f, c) in coded.enumerated() {
    guard let au = HEVCPCMStream.accessUnit(width: width, height: height, coded: c, first: f == 0) else { return nil }
    units.append(au)
  }
  return (units, PCMStream.expected(width: width, height: height, frames: coded))
}

@Test func theParameterSetsSayMainProfileAndThePicturesSize() throws {
  let sets = try #require(HEVCPCMStream.parameterSets(width: 160, height: 144))
  let u = HEVCAnalysis.split(sets)
  #expect(u.map { $0.type } == [32, 33, 34])
  #expect(u.allSatisfy { $0.layer == 0 && $0.temporalID == 0 && $0.longStartCode })
  #expect(Array(sets[4..<6]) == [0x40, 1] && sets.count > 40)
  let sps = try #require(HEVCAnalysis.parseSPS(u[1].rbsp))
  #expect(sps.profile == 1 && sps.tier == 0 && sps.level == 93)
  #expect(sps.width == 160 && sps.height == 144 && sps.codedWidth == 160 && sps.codedHeight == 144)
  #expect(sps.chromaFormat == 1 && sps.lumaDepth == 8 && sps.chromaDepth == 8)
  #expect(sps.log2MinCodingBlock == 4 && sps.log2CodingTreeBlock == 4)
  // The VPS: ids and the reserved bits the standard fixes.
  var v = StreamBitReader(u[0].rbsp)
  #expect(v.bits(4) == 0 && v.bit() == 1 && v.bit() == 1 && v.bits(6) == 0 && v.bits(3) == 0 && v.bit() == 1 && v.bits(16) == 0xFFFF)
  // Every unit ends with its stop bit.
  for unit in u {
    let last = unit.rbsp.last ?? 0
    #expect(last != 0 && (last & (0 &- last)) != 0)
  }
}

@Test func aSizeThatIsNotWholeBlocksHasNoHEVCStream() {
  #expect(HEVCPCMStream.parameterSets(width: 100, height: 144) == nil)
  #expect(HEVCPCMStream.parameterSets(width: 0, height: 16) == nil)
  let c = PCMStream.CodedFrame(idr: true, frameNum: 0, idrID: 0, content: 0, pcm: [true])
  #expect(HEVCPCMStream.picture(width: 16, height: 18, coded: c) == nil)
  #expect(HEVCPCMStream.picture(width: 32, height: 16, coded: c) == nil)
}

@Test func anIDRPictureIsOneSliceWhoseCodingUnitsAreTheFramesSamples() throws {
  let (units, wanted) = try #require(hevcStream("I", width: 48, height: 32))
  let read = try #require(readHEVC(units[0]))
  #expect(read.types == [32, 33, 34, 19])
  #expect(read.kinds == [2])
  #expect(read.pictures == wanted)
}

@Test func theMixedPatternDecodesToWhatTheStreamComputesTo() throws {
  let pattern = "ISMIMSMMISMS"
  let (units, wanted) = try #require(hevcStream(pattern, width: 160, height: 144))
  var stream: [UInt8] = []
  for u in units { stream += u }
  let read = try #require(readHEVC(stream))
  #expect(read.pictures.count == pattern.utf8.count)
  for i in 0..<read.pictures.count { #expect(read.pictures[i] == wanted[i], "picture \(i)") }
  // The first is I; the rest are P, except the IDR pictures.
  var want: [Int] = []
  for c in pattern.utf8 { want.append(c == 0x49 ? 2 : 1) }
  #expect(read.kinds == want)
  // The pictures are cut back into the access units they were made as.
  let cut = HEVCAnalysis.accessUnits(stream)
  #expect(cut == units)
}

@Test func theSliceUnitsHaveTheTypesOfAnIDRAndATrailingPicture() throws {
  let (units, _) = try #require(hevcStream("ISM", width: 32, height: 32))
  let types = HEVCAnalysis.split(units[0] + units[1] + units[2]).map { $0.type }
  #expect(types == [32, 33, 34, 19, 1, 1])
  let slices = HEVCAnalysis.split(units[0] + units[1]).filter { $0.isSlice }
  #expect(HEVCAnalysis.sliceType(slices[0]) == 2 && HEVCAnalysis.sliceType(slices[1]) == 1)
}

@Test func theAnalysisReadsAConformanceWindowAndSubLayers() {
  // A hand-made SPS: two sub-layers, 4:2:0, 1920 by 1088 with 8 rows cropped at the bottom (4 chroma units).
  var w = StreamBitWriter()
  w.bits(0, 4)
  w.bits(1, 3)
  w.bit(1)
  w.bits(0, 2)
  w.bit(1)  // tier high
  w.bits(1, 5)
  w.bits(0, 32)
  w.bits(0, 4)
  w.bits(0, 32)
  w.bits(0, 12)
  w.bits(120, 8)  // level 4
  w.bit(1)  // sub-layer 0: profile present
  w.bit(1)  // and level present
  w.bits(0, 14)  // reserved_zero_2bits for the sub-layers from 1 to 7
  for _ in 0..<88 { w.bit(0) }
  w.bits(90, 8)
  w.ue(0)
  w.ue(1)
  w.ue(1920)
  w.ue(1088)
  w.bit(1)
  w.ue(0)
  w.ue(0)
  w.ue(0)
  w.ue(4)
  w.ue(0)  // bit depths, POC
  w.ue(0)
  w.ue(0)
  w.bit(1)
  for _ in 0..<2 {
    w.ue(2)
    w.ue(1)
    w.ue(0)
  }
  w.ue(0)
  w.ue(3)  // min CB 8, tree 64
  w.trailing()
  let sps = HEVCAnalysis.parseSPS(w.bytes)
  #expect(sps?.tier == 1 && sps?.profile == 1 && sps?.level == 120)
  #expect(sps?.codedWidth == 1920 && sps?.codedHeight == 1088 && sps?.width == 1920 && sps?.height == 1080)
  #expect(sps?.log2MinCodingBlock == 3 && sps?.log2CodingTreeBlock == 6)
}
