// SPDX-License-Identifier: BSD-3-Clause

// The `.vxm` model container (D208, vxm(5)) as the Zhouyi backend takes it: what `vx npu convert` makes of a
// compiled graph (Graph.swift) on the host, and what the device reads in place, so that the device never parses
// the compiler's FlatBuffer or its ELF.
//
// A file is a 16-byte head, one message in the IPC wire format (D6; the one record that describes the model) and
// the blobs the record names, each on 8 bytes:
//
//     0   u32  "VXM1"
//     4   u32  the message's length, a multiple of 8
//     8   u32  where the first blob starts
//     12  u32  0
//     16  the message: header kind `event`, ordinal `vxmOrdinal`; the body below
//
// The body's inline part (112 bytes; offsets from the body's start):
//
//     0   u32  version, 1                        4   u32  payload kind (1 zhouyi, 2 tosa: not run here)
//     8   u32  the device word (the target)     12   u32  the compiler's build
//     16  u32  stack size                       20   u32  stack alignment
//     24  u32  weight bytes                     28   u32  zero-copy bytes
//     32  bytes  the backend's name             48   bytes  the target's name
//     64  vector of tensors (inputs, 32 bytes each: size, id, section, offset, data type, scale, zero point, 0)
//     80  vector of tensors (outputs)
//     96  vector of blobs (24 bytes each: kind u32, 0, offset u64, size u64)
//
// The blobs: 1 text, 2 rodata, 3 descriptor, 4 weights (the graph's weight note), and tables of little-endian
// words, each record a fixed number of them: 5 static sections (source offset, size, alignment, type,
// destination offset, 0), 6 reuse sections (size, alignment, type, 0), 7 parameters (offset in the map, is-reuse,
// section, sub-offset, mask), 8 remap entries (type, entry offset, next type, next offset), 9 subgraphs (id, text
// offset, bss, rodata offset, rodata size, descriptor offset, descriptor size, printf size, profiler size, private
// data size, warm-up, precursors, private buffers). Every number is a fact of the graph that
// `ZhouyiGraph.parse` read; the blobs' bytes are the graph's own.

import IPCWire

/// A `.vxm` the reader or writer refuses, and why.
public struct VxmError: Error, Equatable, CustomStringConvertible, Sendable {
  public let description: String
  public init(_ description: String) { self.description = description }
}

public enum VxmPayload {
  public static let zhouyi: UInt32 = 1
  /// A TOSA program for the CPU executor and the NPU's own lowering: the container leaves room for it, no backend
  /// takes it yet.
  public static let tosa: UInt32 = 2
}

public enum ZhouyiVxm {
  public static let magic: UInt32 = 0x314D_5856  // "VXM1", little-endian
  public static let version: UInt32 = 1
  public static let backendName = "zhouyi"
  public static let headSize = 16
  /// The inline part of the record's body.
  public static let inlineSize = 112
  public static let tensorSize = 32
  public static let blobEntrySize = 24
  public static let maxTensors = 16

  /// The record's ordinal: a hash of the name, as every method's (IPCWire).
  public static var ordinal: UInt64 {
    let name = Array("vectraos.accel.Model.record".utf8)
    return methodOrdinal(name.span)
  }

  enum Kind {
    static let text: UInt32 = 1
    static let rodata: UInt32 = 2
    static let descriptor: UInt32 = 3
    static let weights: UInt32 = 4
    static let statics: UInt32 = 5
    static let reuses: UInt32 = 6
    static let params: UInt32 = 7
    static let remaps: UInt32 = 8
    static let subgraphs: UInt32 = 9
    static let all: [UInt32] = [1, 2, 3, 4, 5, 6, 7, 8, 9]
  }

  static func put32(_ out: inout [UInt8], _ v: UInt32) {
    for i in 0..<4 { out.append(UInt8(truncatingIfNeeded: v >> UInt32(8 * i))) }
  }

  static func words(_ ws: [UInt32]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(ws.count * 4)
    for w in ws { put32(&out, w) }
    return out
  }

  // MARK: Writing

  /// The `.vxm` of the graph in `file` (which `graph` was parsed from).
  public static func encode(_ graph: ZhouyiGraph, file: ZhouyiBytes) throws(VxmError) -> [UInt8] {
    guard graph.inputs.count <= maxTensors, graph.outputs.count <= maxTensors else { throw VxmError("too many tensors") }
    guard let text = file.bytes(graph.text.offset, graph.text.size), let rodata = file.bytes(graph.rodata.offset, graph.rodata.size),
      let descriptor = file.bytes(graph.descriptor.offset, graph.descriptor.size),
      let weights = file.bytes(graph.weight.offset, graph.weight.size)
    else { throw VxmError("a section of the graph lies outside its file") }
    var staticWords: [UInt32] = []
    for s in graph.statics { staticWords += [s.srcOffset, s.size, s.align, s.type, s.dstOffset, 0] }
    var reuseWords: [UInt32] = []
    for r in graph.reuses { reuseWords += [r.size, r.align, r.type, 0] }
    var paramWords: [UInt32] = []
    for p in graph.params { paramWords += [p.offsetInMap, p.isReuse ? 1 : 0, UInt32(p.section), p.subOffset, p.mask] }
    var remapWords: [UInt32] = []
    for r in graph.remaps { remapWords += [r.type, r.entryOffset, r.nextType, r.nextOffset] }
    var subgraphWords: [UInt32] = []
    for s in graph.subgraphs {
      subgraphWords += [
        s.id, s.textOffset, s.bss, s.rodataOffset, s.rodataSize, s.descriptorOffset, s.descriptorSize, s.printfSize, s.profilerSize,
        s.privateDataSize, s.warmup, UInt32(bitPattern: s.precursors), UInt32(truncatingIfNeeded: s.privateBuffers),
      ]
    }
    let blobs: [(UInt32, [UInt8])] = [
      (Kind.text, text), (Kind.rodata, rodata), (Kind.descriptor, descriptor), (Kind.weights, weights),
      (Kind.statics, words(staticWords)), (Kind.reuses, words(reuseWords)), (Kind.params, words(paramWords)),
      (Kind.remaps, words(remapWords)), (Kind.subgraphs, words(subgraphWords)),
    ]

    // The message's size is known before the blobs' places: its blobs vector has a fixed count.
    let backend = Array(backendName.utf8)
    let target = Array(graph.targetName.utf8)
    let size = MessageHeader.size + inlineSize + wireAligned(backend.count) + wireAligned(target.count)
      + (graph.inputs.count + graph.outputs.count) * tensorSize + blobs.count * blobEntrySize
    let start = headSize + size
    var places: [(offset: Int, size: Int)] = []
    var at = wireAligned(start)
    for b in blobs {
      places.append((at, b.1.count))
      at = wireAligned(at + b.1.count)
    }

    var message = [UInt8](repeating: 0xEE, count: size)
    var handles = [UInt32](repeating: 0, count: 0)
    var length = 0
    do throws(WireError) {
      var bytes = message.mutableSpan
      var e = Encoder(bytes: bytes.mutableBytes, handles: handles.mutableSpan)
      try e.header(MessageHeader(txid: 0, kind: .event, ordinal: ordinal))
      try e.beginBody(inlineSize: inlineSize)
      try e.store(version, at: 0)
      try e.store(VxmPayload.zhouyi, at: 4)
      try e.store(graph.device, at: 8)
      try e.store(graph.buildVersion, at: 12)
      try e.store(graph.stackSize, at: 16)
      try e.store(graph.stackAlignBytes, at: 20)
      try e.store(graph.weightBytes, at: 24)
      try e.store(graph.zeroCopyBytes, at: 28)
      try e.storeBytes(backend.span.bytes, at: 32)
      try e.storeBytes(target.span.bytes, at: 48)
      for (field, list) in [(64, graph.inputs), (80, graph.outputs)] {
        let base = try e.storeVector(count: list.count, elementSize: tensorSize, at: field)
        for (i, t) in list.enumerated() {
          let o = base + i * tensorSize
          try e.store(t.size, at: o)
          try e.store(t.id, at: o + 4)
          try e.store(UInt32(t.section), at: o + 8)
          try e.store(t.offset, at: o + 12)
          try e.store(t.dataType, at: o + 16)
          try e.store(t.scaleBits, at: o + 20)
          try e.store(UInt32(bitPattern: t.zeroPoint), at: o + 24)
        }
      }
      let base = try e.storeVector(count: blobs.count, elementSize: blobEntrySize, at: 96)
      for (i, b) in blobs.enumerated() {
        let o = base + i * blobEntrySize
        try e.store(b.0, at: o)
        try e.store(UInt64(places[i].offset), at: o + 8)
        try e.store(UInt64(b.1.count), at: o + 16)
      }
      length = e.finish().byteCount
    } catch {
      throw VxmError("the record doesn't encode: \(error)")
    }
    guard length == size else { throw VxmError("the record is \(length) bytes, not the \(size) planned") }

    var out: [UInt8] = []
    out.reserveCapacity(at)
    put32(&out, magic)
    put32(&out, UInt32(size))
    put32(&out, UInt32(wireAligned(start)))
    put32(&out, 0)
    out += message
    for (i, b) in blobs.enumerated() {
      while out.count < places[i].offset { out.append(0) }
      out += b.1
    }
    while out.count < at { out.append(0) }
    return out
  }

  // MARK: Reading

  /// What a `.vxm` says before its tables are read: the payload and the names, for `caps` and for the refusals.
  public struct Head: Equatable, Sendable {
    public var payload: UInt32
    public var backend: String
    public var target: String
  }

  /// The graph in `file`, its sections as offsets into `file` (so the loader, which reads a graph's sections from the
  /// bytes it was parsed from, places it from the `.vxm` itself), with every table checked as the compiler's file
  /// was: `validate` is the same.
  public static func decode(_ file: ZhouyiBytes) throws(VxmError) -> ZhouyiGraph {
    guard file.u32(0) == magic else { throw VxmError("not a model: the magic isn't VXM1") }
    guard let length = file.u32(4), let blobsAt = file.u32(8), file.u32(12) == 0, length % 8 == 0, length >= UInt32(MessageHeader.size + inlineSize),
      Int(blobsAt) >= headSize + Int(length), Int(blobsAt) % 8 == 0, file.slice(headSize, Int(length)) != nil, Int(blobsAt) <= file.count
    else { throw VxmError("the head is not a model's") }
    var graph = ZhouyiGraph()
    var places: [(kind: UInt32, offset: Int, size: Int)] = []
    var backend = ""
    var target = ""
    do throws(WireError) {
      // The record is small (under a kilobyte): read from a copy, in place in it.
      guard let record = file.bytes(headSize, Int(length)) else { throw WireError.truncated }
      var d = try Decoder(bytes: record.span.bytes, handles: [UInt32]().span)
      guard d.header.kind == .event, d.header.txid == 0, d.header.ordinal == ordinal else { throw WireError.invalidValue }
      try d.beginBody(inlineSize: inlineSize)
      guard try d.load(UInt32.self, at: 0) == version else { throw WireError.unsupportedVersion }
      let payload = try d.load(UInt32.self, at: 4)
      guard payload == VxmPayload.zhouyi else { throw WireError.invalidValue }
      graph.device = try d.load(UInt32.self, at: 8)
      graph.buildVersion = try d.load(UInt32.self, at: 12)
      graph.stackSize = try d.load(UInt32.self, at: 16)
      graph.stackAlignBytes = try d.load(UInt32.self, at: 20)
      graph.weightBytes = try d.load(UInt32.self, at: 24)
      graph.zeroCopyBytes = try d.load(UInt32.self, at: 28)
      backend = ascii(try d.loadBytes(at: 32))
      target = ascii(try d.loadBytes(at: 48))
      for field in [64, 80] {
        guard let (count, base) = try d.loadVector(at: field, elementSize: tensorSize), count <= maxTensors else {
          throw WireError.tooLarge
        }
        for i in 0..<count {
          let o = base + i * tensorSize
          let t = ZhouyiTensor(
            size: try d.load(UInt32.self, at: o), id: try d.load(UInt32.self, at: o + 4), section: Int(try d.load(UInt32.self, at: o + 8)),
            offset: try d.load(UInt32.self, at: o + 12), dataType: try d.load(UInt32.self, at: o + 16),
            scaleBits: try d.load(UInt32.self, at: o + 20), zeroPoint: Int32(bitPattern: try d.load(UInt32.self, at: o + 24)))
          if field == 64 { graph.inputs.append(t) } else { graph.outputs.append(t) }
        }
      }
      guard let (count, base) = try d.loadVector(at: 96, elementSize: blobEntrySize), count == Kind.all.count else {
        throw WireError.invalidValue
      }
      for i in 0..<count {
        let o = base + i * blobEntrySize
        let offset = try d.load(UInt64.self, at: o + 8)
        let size = try d.load(UInt64.self, at: o + 16)
        guard offset <= UInt64(file.count), size <= UInt64(file.count) - offset, offset % 8 == 0, offset >= UInt64(blobsAt) else {
          throw WireError.outOfBounds
        }
        places.append((try d.load(UInt32.self, at: o), Int(offset), Int(size)))
      }
      try d.finish()
    } catch {
      throw VxmError("the record is refused: \(error)")
    }
    guard backend.utf8.elementsEqual(backendName.utf8) else { throw VxmError("the model is for the backend '\(backend)', not '\(backendName)'") }
    for (i, p) in places.enumerated() where p.kind != Kind.all[i] { throw VxmError("the blob table isn't in order") }
    func place(_ k: UInt32) -> (offset: Int, size: Int) { (places[Int(k) - 1].offset, places[Int(k) - 1].size) }
    graph.text = place(Kind.text)
    graph.rodata = place(Kind.rodata)
    graph.descriptor = place(Kind.descriptor)
    graph.weight = place(Kind.weights)

    func table(_ k: UInt32, words w: Int) throws(VxmError) -> (offset: Int, count: Int) {
      let p = place(k)
      guard p.size % (4 * w) == 0 else { throw VxmError("a table of the model has a partial record") }
      return (p.offset, p.size / (4 * w))
    }
    func word(_ at: Int) -> UInt32 { file.u32(at) ?? 0 }
    let statics = try table(Kind.statics, words: 6)
    for i in 0..<statics.count {
      let o = statics.offset + 24 * i
      graph.statics.append(
        ZhouyiStaticSection(
          srcOffset: word(o), size: word(o + 4), align: word(o + 8), type: word(o + 12), dstOffset: word(o + 16), subSections: []))
    }
    let reuses = try table(Kind.reuses, words: 4)
    for i in 0..<reuses.count {
      let o = reuses.offset + 16 * i
      graph.reuses.append(ZhouyiReuseSection(size: word(o), align: word(o + 4), type: word(o + 8), subSections: []))
    }
    let params = try table(Kind.params, words: 5)
    graph.params.reserveCapacity(params.count)
    for i in 0..<params.count {
      let o = params.offset + 20 * i
      graph.params.append(
        ZhouyiParam(offsetInMap: word(o), isReuse: word(o + 4) != 0, section: Int(word(o + 8)), subOffset: word(o + 12), mask: word(o + 16)))
    }
    let remaps = try table(Kind.remaps, words: 4)
    for i in 0..<remaps.count {
      let o = remaps.offset + 16 * i
      graph.remaps.append(ZhouyiRemap(type: word(o), entryOffset: word(o + 4), nextType: word(o + 8), nextOffset: word(o + 12)))
    }
    let subgraphs = try table(Kind.subgraphs, words: 13)
    for i in 0..<subgraphs.count {
      let o = subgraphs.offset + 52 * i
      graph.subgraphs.append(
        ZhouyiSubgraph(
          id: word(o), textOffset: word(o + 4), bss: word(o + 8), rodataOffset: word(o + 12), rodataSize: word(o + 16),
          descriptorOffset: word(o + 20), descriptorSize: word(o + 24), printfSize: word(o + 28), profilerSize: word(o + 32),
          privateDataSize: word(o + 36), warmup: word(o + 40), precursors: Int32(bitPattern: word(o + 44)),
          privateBuffers: Int(Int32(bitPattern: word(o + 48)))))
    }
    guard graph.targetName.utf8.elementsEqual(target.utf8) else { throw VxmError("the model names the target '\(target)', its device word says '\(graph.targetName)'") }
    guard graph.isa == 5, graph.arch == 0, graph.config == 1204, graph.revision == 0 else {
      throw VxmError("target \(graph.targetName) is not found (this unit is X2_1204)")
    }
    for (i, t) in graph.inputs.enumerated() where Int(t.id) != i { throw VxmError("an input's id is not its place") }
    for (i, t) in graph.outputs.enumerated() where Int(t.id) != i { throw VxmError("an output's id is not its place") }
    do throws(ZhouyiGraphError) { try graph.validate() } catch { throw VxmError("\(error)") }
    return graph
  }

  /// The payload and the names of a `.vxm`, without its tables: what a driver says of a model it refuses.
  public static func head(_ file: ZhouyiBytes) -> Head? {
    guard file.u32(0) == magic, let length = file.u32(4), let record = file.bytes(headSize, Int(length)) else { return nil }
    do throws(WireError) {
      var d = try Decoder(bytes: record.span.bytes, handles: [UInt32]().span)
      try d.beginBody(inlineSize: inlineSize)
      let payload = try d.load(UInt32.self, at: 4)
      _ = try d.load(UInt32.self, at: 8)
      let backend = ascii(try d.loadBytes(at: 32))
      let target = ascii(try d.loadBytes(at: 48))
      return Head(payload: payload, backend: backend, target: target)
    } catch {
      return nil
    }
  }

  static func ascii(_ span: RawSpan) -> String {
    var bytes: [UInt8] = []
    for i in 0..<min(span.byteCount, 32) {
      let b = span.load(fromByteOffset: i, as: UInt8.self)
      bytes.append(b >= 0x20 && b < 0x7F ? b : 0x3F)
    }
    return String(decoding: bytes, as: UTF8.self)
  }
}
