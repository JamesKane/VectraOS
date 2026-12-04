// SPDX-License-Identifier: Apache-2.0

// The compiled graph of Arm China's Compass compiler (a Zhouyi v3 / X2 program), read in place: the container the
// compiler's runtime wraps it in, its ELF, the ELF's `.note.aipu` notes and the descriptors in them (sections,
// buffers, parameter maps, subgraphs, tensors). Pure logic: the device loader (Loader.swift) and the host's summary
// read the same bytes through it.
//
// The layout of the notes, the descriptor records and the rules that reject a file were taken from Arm China's
// Compass NPU user-mode driver (Apache-2.0, Copyright (C) 2023-2025 Arm Technology (China) Co. Ltd.):
// src/common/parser_base.{h,cpp}, src/zhouyi_v3x/common/parser_elf.{h,cpp} and graph_v3x.h at commit 2868d53
// (4.3.0). The code is our own, written from those files' structures; it copies none of it. The wrapper around the
// ELF is the compiler runtime's FlatBuffer, which no source we may read documents: the only fact used is in the
// bytes (a 32-bit length, then the ELF, which a graph file always has; see `ZhouyiGraph.elfOffset`).

/// A read-only view of bytes: bounds-checked little-endian reads and sub-views. The memory it views must outlive it.
@safe public struct ZhouyiBytes {
  @unsafe private let base: UnsafeRawPointer?
  public let count: Int

  @unsafe public init(base: UnsafeRawPointer?, count: Int) {
    unsafe self.base = base
    self.count = unsafe base == nil ? 0 : count
  }

  public func u8(_ o: Int) -> UInt8? {
    guard o >= 0, o < count, let base = unsafe base else { return nil }
    return unsafe base.load(fromByteOffset: o, as: UInt8.self)
  }

  public func u16(_ o: Int) -> UInt16? {
    guard o >= 0, o <= count - 2, let base = unsafe base else { return nil }
    return unsafe base.loadUnaligned(fromByteOffset: o, as: UInt16.self)
  }

  public func u32(_ o: Int) -> UInt32? {
    guard o >= 0, o <= count - 4, let base = unsafe base else { return nil }
    return unsafe base.loadUnaligned(fromByteOffset: o, as: UInt32.self)
  }

  /// The bytes `[offset, offset + length)`, or nil if they aren't all inside.
  public func slice(_ offset: Int, _ length: Int) -> ZhouyiBytes? {
    guard offset >= 0, length >= 0, offset <= count, length <= count - offset, let base = unsafe base else { return nil }
    return unsafe ZhouyiBytes(base: base + offset, count: length)
  }

  /// Copies `[offset, offset + length)` to `destination` (which must hold them): false if they aren't all inside.
  public func copy(_ offset: Int, _ length: Int, to destination: UnsafeMutableRawPointer) -> Bool {
    guard offset >= 0, length >= 0, offset <= count, length <= count - offset, let base = unsafe base else { return false }
    if length > 0 { unsafe destination.copyMemory(from: base + offset, byteCount: length) }
    return true
  }

  public func bytes(_ offset: Int, _ length: Int) -> [UInt8]? {
    guard let view = slice(offset, length) else { return nil }
    var out = [UInt8](repeating: 0, count: length)
    if length > 0 {
      let ok = out.withUnsafeMutableBytes { unsafe view.copy(0, length, to: $0.baseAddress!) }
      if !ok { return nil }
    }
    return out
  }

  /// Whether `[offset, offset + text.count)` equals the ASCII `text`.
  public func has(_ text: StaticString, at offset: Int) -> Bool {
    let n = text.utf8CodeUnitCount
    guard let view = slice(offset, n) else { return false }
    for i in 0..<n {
      let expected = unsafe text.utf8Start[i]
      if view.u8(i) != expected { return false }
    }
    return true
  }
}

/// Why a file is not a graph this loader runs.
public struct ZhouyiGraphError: Error, Equatable, CustomStringConvertible, Sendable {
  public let description: String
  public init(_ description: String) { self.description = description }
}

/// A sub-section of a section (parser_base.h, `SubSectionDesc`): a tensor, a table or a plain range, with the offsets
/// in the read-only data that hold its address.
public struct ZhouyiSubSection: Equatable, Sendable {
  public var offset: UInt32
  public var size: UInt32
  public var type: UInt32
  public var id: UInt32
  public var dataType: UInt32
  public var scaleBits: UInt32
  public var zeroPoint: Int32
  public var mask: UInt32
  /// Where the section's address goes, as offsets in the rodata then the descriptor (the one map the loader patches).
  public var roOffsets: [UInt32]

  public var scale: Float { Float(bitPattern: scaleBits) }
}

public enum ZhouyiSubSectionType {
  public static let input: UInt32 = 0
  public static let output: UInt32 = 1
  public static let interDump: UInt32 = 2
  public static let constant: UInt32 = 4
  public static let profiler: UInt32 = 10
  public static let printf: UInt32 = 12
  public static let layerCounter: UInt32 = 13
  public static let zeroCopyConstant: UInt32 = 15
  public static let outputShape: UInt32 = 16
  public static let segmentMMU: UInt32 = 255
}

/// A static (weight) section: its bytes are in the graph's weight note at `srcOffset`; the loader places them at
/// `dstOffset` of the weight buffer (or of the zero-copy buffer, for type 15).
public struct ZhouyiStaticSection: Equatable, Sendable {
  public var srcOffset: UInt32
  public var size: UInt32
  public var align: UInt32
  public var type: UInt32
  public var dstOffset: UInt32
  public var subSections: [ZhouyiSubSection]
}

/// A reuse section: memory the run needs (inputs, outputs, intermediates, tables), allocated, not loaded.
public struct ZhouyiReuseSection: Equatable, Sendable {
  public var size: UInt32
  public var align: UInt32
  public var type: UInt32
  public var subSections: [ZhouyiSubSection]
}

/// An input, an output or another named buffer of a graph (`GraphIOTensorDesc`).
public struct ZhouyiTensor: Equatable, Sendable {
  public var size: UInt32
  public var id: UInt32
  /// The reuse section it lies in, and where.
  public var section: Int
  public var offset: UInt32
  public var dataType: UInt32
  public var scaleBits: UInt32
  public var zeroPoint: Int32
  public var scale: Float { Float(bitPattern: scaleBits) }

  /// `aipu_data_type_t`: 0 none, 1 bool, 2 u8, 3 s8, 4 u16, 5 s16, 6 u32, 7 s32 ...
  public var dataTypeName: String {
    switch dataType {
    case 1: return "bool"
    case 2: return "u8"
    case 3: return "s8"
    case 4: return "u16"
    case 5: return "s16"
    case 6: return "u32"
    case 7: return "s32"
    default: return "type\(dataType)"
    }
  }
}

/// One address the loader writes into the rodata or descriptor (the vendor's `GraphParamMapLoadDesc`): the word at
/// `offsetInMap` becomes `(address & mask) | (old & ~mask)`, the address being the base of section `section` (a reuse
/// section, or a static one) plus `subOffset`.
public struct ZhouyiParam: Equatable, Sendable {
  public var offsetInMap: UInt32
  public var isReuse: Bool
  public var section: Int
  public var subOffset: UInt32
  public var mask: UInt32
}

/// A word the loader writes into a section from the base of another (the vendor's `RemapEntry`).
public struct ZhouyiRemap: Equatable, Sendable {
  /// Section kinds: 0 rodata, 1 descriptor, 2 text.
  public var type: UInt32
  public var entryOffset: UInt32
  public var nextType: UInt32
  public var nextOffset: UInt32
}

/// A subgraph: a group of tasks of the same code, run on one core (`ElfSubGraphDesc`).
public struct ZhouyiSubgraph: Equatable, Sendable {
  public var id: UInt32
  public var textOffset: UInt32
  public var bss: UInt32
  public var rodataOffset: UInt32
  public var rodataSize: UInt32
  public var descriptorOffset: UInt32
  public var descriptorSize: UInt32
  public var printfSize: UInt32
  public var profilerSize: UInt32
  public var privateDataSize: UInt32
  public var warmup: UInt32
  /// 0 none, 1 immediate (the previous groups), -1 all the groups before it.
  public var precursors: Int32
  public var privateBuffers: Int
}

public enum ZhouyiDependency {
  public static let none: Int32 = 0
  public static let immediate: Int32 = 1
  public static let all: Int32 = -1
}

public struct ZhouyiGraph: Sendable {
  /// The ELF, its sections and the notes.
  public var device: UInt32 = 0
  public var buildVersion: UInt32 = 0
  public var compilerFlag: UInt32 = 0
  public var text = (offset: 0, size: 0)
  public var rodata = (offset: 0, size: 0)
  public var descriptor = (offset: 0, size: 0)
  public var weight = (offset: 0, size: 0)
  /// `.rodata`, the constant data every task's `cp` points to (none in the graphs seen).
  public var constants = (offset: 0, size: 0)
  public var comment: [UInt8] = []

  public var stackSize: UInt32 = 0
  public var stackAlignBytes: UInt32 = 0
  public var statics: [ZhouyiStaticSection] = []
  public var reuses: [ZhouyiReuseSection] = []
  public var params: [ZhouyiParam] = []
  public var remaps: [ZhouyiRemap] = []
  public var subgraphs: [ZhouyiSubgraph] = []
  public var inputs: [ZhouyiTensor] = []
  public var outputs: [ZhouyiTensor] = []
  public var printfs: [ZhouyiTensor] = []
  public var layerCounters: [ZhouyiTensor] = []
  public var interDumps: [ZhouyiTensor] = []
  /// The segment MMU configurations the file carries (0: the loader writes the default).
  public var segmentMMUCount: UInt32 = 0
  public var gmBuffers: UInt32 = 0
  public var weightBytes: UInt32 = 0
  public var zeroCopyBytes: UInt32 = 0

  /// `device`'s fields (parser_base.h): ISA version (5 is the X2 of Zhouyi v3), the hardware configuration (1204),
  /// the revision and the architecture.
  public var isa: UInt32 { (device >> 16) & 0xF }
  public var config: UInt32 { device & 0xFFFF }
  public var revision: UInt32 { device >> 28 }
  public var arch: UInt32 { (device >> 20) & 0xFF }

  /// The target's name as the compiler writes it: `X2_1204` for ISA 5, configuration 1204.
  public var targetName: String {
    var s = isa > 3 ? "X\(isa - 3)" : "Z\(isa)"
    if revision == 1 { s += "P" } else if revision == 2 { s += "S" }
    var c = "\(config)"
    while c.utf8.count < 4 { c = "0" + c }
    return s + "_" + c
  }
}

// MARK: - The container and the ELF

private let elfHeaderSize = 52
private let sectionHeaderSize = 40

extension ZhouyiGraph {
  /// Where the ELF starts in a graph file: the compiler runtime's file is a FlatBuffer holding the ELF as a vector of
  /// bytes, a 32-bit length before it. Found as the vector whose length reaches the ELF's end (its section header
  /// table's end) within the first 4 KiB, or 0 for a file that is itself an ELF.
  public static func elfOffset(in file: ZhouyiBytes) -> Int? {
    if file.has("\u{7f}ELF", at: 0) { return 0 }
    var o = 4
    while o + 4 <= min(file.count, 4096) {
      if file.has("\u{7f}ELF", at: o), let length = file.u32(o - 4), Int(length) <= file.count - o, length >= UInt32(elfHeaderSize) {
        return o
      }
      o += 4
    }
    return nil
  }

  /// Reads the graph in `file`. A file that isn't one the vendor's loader would run is refused for the reasons it
  /// refuses it: not an ELF of machine 0x29a, no `.text` or `.note.aipu`, a note it needs missing, a record that runs
  /// past its note; and ours: a graph this loader does not run (more than one feature map list, private buffers, a
  /// section of no size, a target other than X2).
  public static func parse(_ file: ZhouyiBytes) throws(ZhouyiGraphError) -> ZhouyiGraph {
    guard let start = elfOffset(in: file), let elf = file.slice(start, file.count - start) else {
      throw ZhouyiGraphError("not a graph: no ELF in the file")
    }
    // parse_graph_header_check: e_type 2 (executable), e_machine 0x29a, e_version 1; a 32-bit little-endian file.
    guard elf.count >= elfHeaderSize, elf.u8(4) == 1, elf.u8(5) == 1 else { throw ZhouyiGraphError("not a graph: not a 32-bit little-endian ELF") }
    guard elf.u16(16) == 2 else { throw ZhouyiGraphError("ELF e_type is invalid") }
    guard elf.u16(18) == 0x29A else { throw ZhouyiGraphError("ELF e_machine is invalid (not an Arm China NPU program)") }
    guard elf.u32(20) == 1 else { throw ZhouyiGraphError("ELF e_version is invalid") }
    guard let shoff = elf.u32(32), let shentsize = elf.u16(46), let shnum = elf.u16(48), let shstrndx = elf.u16(50),
      Int(shentsize) == sectionHeaderSize, shnum > 0, shstrndx < shnum
    else { throw ZhouyiGraphError("ELF section headers are invalid") }

    func header(_ i: Int) -> (name: Int, offset: Int, size: Int)? {
      let h = Int(shoff) + i * sectionHeaderSize
      guard let n = elf.u32(h), let o = elf.u32(h + 16), let s = elf.u32(h + 20), elf.slice(Int(o), Int(s)) != nil else { return nil }
      return (Int(n), Int(o), Int(s))
    }
    guard let strings = header(Int(shstrndx)) else { throw ZhouyiGraphError("ELF section name table is invalid") }

    var graph = ZhouyiGraph()
    var haveText = false
    var notes: (offset: Int, size: Int)?
    for i in 0..<Int(shnum) {
      guard let h = header(i) else { throw ZhouyiGraphError("ELF section \(i) lies outside the file") }
      let at = strings.offset + h.name
      if elf.has(".text", at: at), elf.u8(at + 5) == 0 {
        graph.text = (start + h.offset, h.size)
        haveText = true
      } else if elf.has(".rodata", at: at), elf.u8(at + 7) == 0 {
        graph.constants = (start + h.offset, h.size)
      } else if elf.has(".comment", at: at), elf.u8(at + 8) == 0 {
        graph.comment = elf.bytes(h.offset, min(h.size, 4096)) ?? []
      } else if elf.has(".note.aipu", at: at), elf.u8(at + 10) == 0 {
        notes = (h.offset, h.size)
      }
    }
    guard haveText else { throw ZhouyiGraphError("no .text section") }
    guard let notes else { throw ZhouyiGraphError("no .note.aipu section") }

    // The notes (an ELF note is: name size, desc size, type, the name padded to 4, the description padded to 4).
    func note(_ name: StaticString) -> (offset: Int, size: Int)? {
      var o = notes.offset
      let end = notes.offset + notes.size
      while o + 12 <= end {
        guard let nameSize = elf.u32(o), let descSize = elf.u32(o + 4) else { return nil }
        let descAt = o + 12 + ((Int(nameSize) + 3) & ~3)
        guard descAt <= end, Int(descSize) <= end - descAt else { return nil }
        // The note's name is the record's, with its terminating zero counted.
        if Int(nameSize) == name.utf8CodeUnitCount + 1, elf.has(name, at: o + 12) { return (descAt, Int(descSize)) }
        o = descAt + ((Int(descSize) + 3) & ~3)
      }
      return nil
    }
    func place(_ n: (offset: Int, size: Int)?) -> (offset: Int, size: Int) { n.map { (start + $0.offset, $0.size) } ?? (0, 0) }

    graph.rodata = place(note("rodata"))
    graph.descriptor = place(note("desc"))
    graph.weight = place(note("weight"))
    guard let compiler = note("compilermsg"), compiler.size >= 16, let device = elf.u32(compiler.offset + 8),
      let build = elf.u32(compiler.offset + 4), let flag = elf.u32(compiler.offset + 12)
    else { throw ZhouyiGraphError("no compiler message note: the target is not known") }
    graph.device = device
    graph.buildVersion = build
    graph.compilerFlag = flag
    // The vendor's loader finds the target in its table; ours is the one part there is.
    guard graph.isa == 5, graph.arch == 0, graph.config == 1204, graph.revision == 0 else {
      throw ZhouyiGraphError("target \(graph.targetName) is not found (this unit is X2_1204)")
    }
    if let segmentMMU = note("segmmu"), let count = elf.u32(segmentMMU.offset) { graph.segmentMMUCount = count }
    guard graph.segmentMMUCount == 0 else { throw ZhouyiGraphError("a graph with its own segment MMU configurations is not run") }
    if let gm = note("gmconfig"), let control = elf.u32(gm.offset) { graph.gmBuffers = control & 0xF }
    guard let subgraphs = note("subgraphs"), let lists = note("fmlist") else { throw ZhouyiGraphError("the subgraph or feature map list note is missing") }
    try graph.readSubgraphs(elf, subgraphs)
    try graph.readFeatureMaps(elf, lists)
    if let remap = note("remap") { try graph.readRemaps(elf, remap) }
    try graph.validate()
    return graph
  }

  private mutating func readSubgraphs(_ elf: ZhouyiBytes, _ note: (offset: Int, size: Int)) throws(ZhouyiGraphError) {
    func invalid() -> ZhouyiGraphError { ZhouyiGraphError("the subgraph descriptors run past their note") }
    guard let count = elf.u32(note.offset) else { throw invalid() }
    var o = note.offset + 4
    let end = note.offset + note.size
    for _ in 0..<Int(count) {
      // ElfSubGraphDesc without its last word: 14 words and the precursor count; then the precursors; then the
      // count of private buffers.
      guard o + 60 <= end else { throw invalid() }
      func w(_ i: Int) -> UInt32 { elf.u32(o + 4 * i) ?? 0 }
      var sg = ZhouyiSubgraph(
        id: w(0), textOffset: w(2), bss: w(3), rodataOffset: w(4), rodataSize: w(5), descriptorOffset: w(6), descriptorSize: w(7),
        printfSize: w(8), profilerSize: w(9), privateDataSize: w(10), warmup: w(11), precursors: Int32(bitPattern: w(14)), privateBuffers: 0)
      o += 60
      if sg.precursors > 0 { o += 4 * Int(sg.precursors) }
      guard o + 4 <= end, let buffers = elf.u32(o) else { throw invalid() }
      sg.privateBuffers = Int(Int32(bitPattern: buffers))
      o += 4
      subgraphs.append(sg)
    }
  }

  /// One run of `count` section descriptors of `recordWords` words, each followed by its sub-sections.
  private static func readSubSections(
    _ elf: ZhouyiBytes, at offset: inout Int, end: Int, count: UInt32
  ) throws(ZhouyiGraphError) -> [ZhouyiSubSection] {
    var out: [ZhouyiSubSection] = []
    for _ in 0..<Int(count) {
      // SubSectionDesc: offset, size, type, id, data type, scale, zero point, 3 reserved, address mask, count of
      // offsets in the rodata; then those offsets.
      guard offset + 48 <= end else { throw ZhouyiGraphError("a sub-section descriptor runs past its note") }
      func w(_ i: Int) -> UInt32 { elf.u32(offset + 4 * i) ?? 0 }
      var sub = ZhouyiSubSection(
        offset: w(0), size: w(1), type: w(2), id: w(3), dataType: w(4), scaleBits: w(5), zeroPoint: Int32(bitPattern: w(6)), mask: w(10),
        roOffsets: [])
      let n = Int(w(11))
      offset += 48
      guard n <= (end - offset) / 4 else { throw ZhouyiGraphError("a sub-section's offsets run past its note") }
      for _ in 0..<n {
        sub.roOffsets.append(elf.u32(offset) ?? 0)
        offset += 4
      }
      out.append(sub)
    }
    return out
  }

  private mutating func readFeatureMaps(_ elf: ZhouyiBytes, _ note: (offset: Int, size: Int)) throws(ZhouyiGraphError) {
    // FeatureMapList: 2 reserved words and the count of descriptors; then each one's BSS.
    guard let lists = elf.u32(note.offset + 8) else { throw ZhouyiGraphError("the feature map list is short") }
    guard lists == 1 else { throw ZhouyiGraphError("\(lists) feature map lists: only a graph with one is run") }
    var o = note.offset + 12
    let end = note.offset + note.size
    guard o + 16 <= end, let stack = elf.u32(o), let stackAlign = elf.u32(o + 4), let staticCount = elf.u32(o + 8), let reuseCount = elf.u32(o + 12) else {
      throw ZhouyiGraphError("the BSS header runs past its note")
    }
    o += 16
    // parse_bss_section refuses a header with no stack, no stack alignment or no reuse section.
    guard stack != 0, stackAlign != 0, reuseCount != 0 else { throw ZhouyiGraphError("the BSS header is invalid") }
    stackSize = stack
    stackAlignBytes = stackAlign

    var constantEnd: UInt32 = 0
    var zeroCopyEnd: UInt32 = 0
    // The vendor reads each section's type from the last sub-section it read, in this section or an earlier one.
    var lastType: UInt32 = 0
    for index in 0..<Int(staticCount) {
      guard o + 16 <= end, let src = elf.u32(o), let size = elf.u32(o + 4), let align = elf.u32(o + 8), let subs = elf.u32(o + 12) else {
        throw ZhouyiGraphError("a static section descriptor runs past its note")
      }
      o += 16
      let subSections = try ZhouyiGraph.readSubSections(elf, at: &o, end: end, count: subs)
      if let last = subSections.last { lastType = last.type }
      var section = ZhouyiStaticSection(srcOffset: src, size: size, align: align, type: lastType, dstOffset: 0, subSections: subSections)
      for (subIndex, sub) in subSections.enumerated() {
        for ro in sub.roOffsets {
          params.append(ZhouyiParam(offsetInMap: ro, isReuse: false, section: index, subOffset: sub.offset, mask: sub.mask))
        }
        _ = subIndex
      }
      if section.type == ZhouyiSubSectionType.zeroCopyConstant {
        section.dstOffset = ZhouyiGraph.aligned(zeroCopyEnd, align)
        zeroCopyEnd = section.dstOffset &+ size
      } else {
        section.dstOffset = ZhouyiGraph.aligned(constantEnd, align)
        constantEnd = section.dstOffset &+ size
      }
      statics.append(section)
    }
    weightBytes = constantEnd
    zeroCopyBytes = zeroCopyEnd

    for index in 0..<Int(reuseCount) {
      guard o + 16 <= end, let size = elf.u32(o), let align = elf.u32(o + 4), let type = elf.u32(o + 8), let subs = elf.u32(o + 12) else {
        throw ZhouyiGraphError("a reuse section descriptor runs past its note")
      }
      o += 16
      let subSections = try ZhouyiGraph.readSubSections(elf, at: &o, end: end, count: subs)
      for (subIndex, sub) in subSections.enumerated() {
        for ro in sub.roOffsets {
          params.append(ZhouyiParam(offsetInMap: ro, isReuse: true, section: index, subOffset: sub.offset, mask: sub.mask))
        }
        let tensor = ZhouyiTensor(
          size: sub.size, id: sub.id, section: index, offset: sub.offset, dataType: sub.dataType, scaleBits: sub.scaleBits, zeroPoint: sub.zeroPoint)
        switch sub.type {
        case ZhouyiSubSectionType.input: inputs.append(tensor)
        case ZhouyiSubSectionType.output: outputs.append(tensor)
        case ZhouyiSubSectionType.interDump: interDumps.append(tensor)
        case ZhouyiSubSectionType.printf: printfs.append(tensor)
        case ZhouyiSubSectionType.layerCounter: layerCounters.append(tensor)
        case ZhouyiSubSectionType.profiler, ZhouyiSubSectionType.segmentMMU, ZhouyiSubSectionType.outputShape: break
        default: break
        }
        _ = subIndex
      }
      reuses.append(ZhouyiReuseSection(size: size, align: align, type: type, subSections: subSections))
    }
    // sort_io: each list by tensor id, an id beyond the list's length is invalid.
    inputs = try ZhouyiGraph.sorted(inputs)
    outputs = try ZhouyiGraph.sorted(outputs)
  }

  private static func sorted(_ tensors: [ZhouyiTensor]) throws(ZhouyiGraphError) -> [ZhouyiTensor] {
    var out = tensors
    for t in tensors {
      guard Int(t.id) < tensors.count else { throw ZhouyiGraphError("a tensor's id \(t.id) is beyond the \(tensors.count) tensors") }
      out[Int(t.id)] = t
    }
    return out
  }

  private mutating func readRemaps(_ elf: ZhouyiBytes, _ note: (offset: Int, size: Int)) throws(ZhouyiGraphError) {
    guard let count = elf.u32(note.offset) else { throw ZhouyiGraphError("the remap note is short") }
    guard Int(count) <= (note.size - 4) / 16 else { throw ZhouyiGraphError("the remap entries run past their note") }
    for i in 0..<Int(count) {
      let o = note.offset + 4 + 16 * i
      remaps.append(ZhouyiRemap(type: elf.u32(o) ?? 0, entryOffset: elf.u32(o + 4) ?? 0, nextType: elf.u32(o + 8) ?? 0, nextOffset: elf.u32(o + 12) ?? 0))
    }
  }

  /// What this loader doesn't run, and what makes no sense.
  public func validate() throws(ZhouyiGraphError) {
    guard !subgraphs.isEmpty else { throw ZhouyiGraphError("the graph has no subgraph") }
    guard constants.size == 0 else { throw ZhouyiGraphError("a graph with constant data (a .rodata section of the ELF) is not run") }
    for sg in subgraphs {
      guard sg.bss == 0 else { throw ZhouyiGraphError("subgraph \(sg.id) refers to feature map list \(sg.bss)") }
      guard sg.privateBuffers == 0 else { throw ZhouyiGraphError("subgraph \(sg.id) has private buffers, which this loader does not place") }
      guard sg.precursors == ZhouyiDependency.none || sg.precursors == ZhouyiDependency.immediate || sg.precursors == ZhouyiDependency.all else {
        throw ZhouyiGraphError("subgraph \(sg.id) has \(sg.precursors) precursors, a dependency this loader does not build")
      }
      guard Int(sg.textOffset) < text.size, Int(sg.rodataOffset) + Int(sg.rodataSize) <= rodata.size else {
        throw ZhouyiGraphError("subgraph \(sg.id) refers outside the text or rodata")
      }
    }
    for (i, r) in reuses.enumerated() where r.size == 0 { throw ZhouyiGraphError("reuse section \(i) has no size") }
    guard !inputs.isEmpty, !outputs.isEmpty else { throw ZhouyiGraphError("the graph has no input or no output") }
    for t in inputs + outputs {
      guard t.section < reuses.count, UInt64(t.offset) + UInt64(t.size) <= UInt64(reuses[t.section].size) else {
        throw ZhouyiGraphError("a tensor lies outside its section")
      }
    }
    for s in statics {
      guard UInt64(s.srcOffset) + UInt64(s.size) <= UInt64(weight.size) else { throw ZhouyiGraphError("a static section lies outside the weight note") }
    }
    for p in params {
      let map = rodata.size + descriptor.size
      guard Int(p.offsetInMap) + 4 <= map else { throw ZhouyiGraphError("a parameter's offset \(p.offsetInMap) is outside the rodata and descriptor") }
      if p.isReuse {
        guard p.section < reuses.count else { throw ZhouyiGraphError("a parameter names reuse section \(p.section), which is not there") }
      } else {
        guard p.section < statics.count else { throw ZhouyiGraphError("a parameter names static section \(p.section), which is not there") }
      }
    }
    for r in remaps {
      guard r.type <= 2, r.nextType <= 2 else { throw ZhouyiGraphError("a remap entry names a section kind that is not there") }
    }
  }

  /// `size` rounded up to a multiple of `align` (a power of two; 0 means none).
  public static func aligned(_ size: UInt32, _ align: UInt32) -> UInt32 {
    align == 0 ? size : (size &+ align &- 1) & ~(align &- 1)
  }
}
