// SPDX-License-Identifier: BSD-3-Clause

// A recording of processes (M3f): a region per traced process, read back
// as trace files. The session makes each process's region (a Memory with
// the header written, given to the process in its startup block as
// `HandleType.traceRegion`: `region(for:)`), and when the recording ends
// writes every region out as a `.trace` file (docs/trace-format.md),
// compacted to what was written. (The kernel's samples are the launcher's
// to record: trace(8).)
//
// `export` prints each file in base64 over the log, one line a record:
//
//     td-trace NAME OFFSET BASE64     (120 bytes a line)
//     td-trace NAME OFFSET zero COUNT (a run of zeros)
//     td-trace NAME end SIZE
//
// paced to the console (see `perLine`), and `vx trace collect` reassembles
// them from the console. Slow, but the recordings are small and it needs
// no device to the host.
//
// A region's process id is 0xF0000 + its number here.
//
// Every ring is a trace ring, a header then a one ring (D50), read
// through Ring.swift.

import Ring
import Sys
import TraceFormat

public final class TraceSession {
  static let stringsSize = 64 * 1024
  static let rings = 16
  static let recordsPerRing = 8192
  static let ringSize = TraceFormat.ringHeaderSize + RingLayout.size(slotSize: TraceFormat.slotSize, count: recordsPerRing)!
  static let ringsOffset = TraceFormat.headerSize + stringsSize

  let categories: TraceCategory
  public let counterHz: UInt64
  public let start: UInt64
  /// The session's own mapping of a region, for as long as the session is.
  @safe final class Region {
    let address: UnsafeMutableRawPointer
    let length: UInt64
    @unsafe init(_ address: UnsafeMutableRawPointer, length: UInt64) {
      unsafe self.address = unsafe address
      self.length = length
    }
    deinit { try? Memory.unmap(unsafe UInt64(UInt(bitPattern: address)), length: length) }

    func load<T: BitwiseCopyable>(_ type: T.Type, at offset: Int) -> T {
      unsafe address.load(fromByteOffset: offset, as: type)
    }
    func store<T: BitwiseCopyable>(_ value: T, at offset: Int) {
      unsafe address.storeBytes(of: value, toByteOffset: offset, as: T.self)
    }
    func read(at offset: Int, count: Int) -> [UInt8] {
      unsafe [UInt8](UnsafeRawBufferPointer(start: address + offset, count: count))
    }
  }

  /// Each region made, its owner's name, and the session's mapping of it.
  var regions: [(name: String, region: Region)] = []
  var stopped = false

  /// A session whose regions record `categories`.
  public init(categories: TraceCategory) {
    self.categories = categories
    counterHz = Clock.hz
    start = Clock.now()
  }

  /// A new region for the process `name`: a handle to put into its startup
  /// block (it needs MAP_READ and MAP_WRITE of it). The session keeps its
  /// own mapping.
  public func region(for name: String) -> Handle? {
    guard !stopped else { return nil }
    let size = UInt64(Self.ringsOffset + Self.rings * Self.ringSize + 4095) & ~4095
    guard let memory = try? Memory.create(pages: size >> 12),
      let at = try? Memory.map(shared: memory, length: size, Prot.read | Prot.write),
      let p = unsafe UnsafeMutableRawPointer(bitPattern: UInt(at))
    else { return nil }
    let m = unsafe Region(p, length: size)
    m.store(TraceFormat.regionMagic, at: 0)
    m.store(TraceFormat.version, at: 4)
    m.store(counterHz, at: TraceFormat.counterHz)
    m.store(start, at: TraceFormat.start)
    m.store(UInt32(0xF0000 + regions.count + 1), at: TraceFormat.processID)
    m.store(UInt32(Self.rings), at: TraceFormat.ringCount)
    m.store(UInt64(Self.ringSize), at: TraceFormat.ringSize)
    m.store(UInt64(TraceFormat.headerSize), at: TraceFormat.stringsOffset)
    m.store(UInt64(Self.stringsSize), at: TraceFormat.stringsSize)
    m.store(UInt64(Self.ringsOffset), at: TraceFormat.ringsOffset)
    m.store(categories.rawValue, at: TraceFormat.categories)
    regions.append((name, m))
    return memory
  }

  /// Ends the recording: the regions' categories are cleared. (A process
  /// reads them once, as it starts recording, so one still running goes on
  /// writing its own rings.)
  public func stop() {
    guard !stopped else { return }
    stopped = true
    for r in regions { r.region.store(UInt64(0), at: TraceFormat.categories) }
  }

  /// The recording of the region given to `name` (its last), as a trace
  /// file; nil if there's none. (Stop first.)
  public func file(of name: String) -> [UInt8]? {
    let wanted = Array(name.utf8)
    guard let r = regions.last(where: { Array($0.name.utf8) == wanted }) else { return nil }
    return regionFile(r.region)
  }

  // MARK: Export

  /// Stops, then writes every file through `line` (export's lines, above).
  public func export(_ line: (String) -> Void) {
    stop()
    var files: [(name: String, bytes: [UInt8])] = []
    for (i, r) in regions.enumerated() { files.append(("\(i + 1)-\(r.name)", regionFile(r.region))) }
    for f in files { emit(f.name, f.bytes, line) }
  }

  /// The time a line is given: the log has no flow control, and a line the
  /// console doesn't get to shows in `vx trace collect` as a missing piece.
  /// Keep recordings small.
  static let perLine: Int64 = 2_500_000

  func emit(_ name: String, _ bytes: [UInt8], _ line: (String) -> Void) {
    var at = 0, lines = 0
    while at < bytes.count {
      // A run of zeros (the header, rings' padding) is one line.
      var zeros = 0
      while at + zeros < bytes.count && bytes[at + zeros] == 0 { zeros += 1 }
      if zeros >= 120 {
        line("td-trace \(name) \(at) zero \(zeros)")
        at += zeros
      } else {
        let n = min(120, bytes.count - at)
        line("td-trace \(name) \(at) \(Self.base64(bytes[at..<(at + n)]))")
        at += n
      }
      lines += 1
      sleep(until: Clock.monotonic() + Self.perLine)
    }
    line("td-trace \(name) end \(bytes.count)")
  }

  /// A process's region, compacted: the strings used, and each claimed ring
  /// with its records in order from the start. The process could write any of
  /// it, so where things are is what this session laid out.
  func regionFile(_ m: Region) -> [UInt8] {
    let header = m.read(at: 0, count: TraceFormat.headerSize)
    let used = Int(min(m.load(UInt64.self, at: TraceFormat.stringsUsed), UInt64(Self.stringsSize)))
    let strings = m.read(at: TraceFormat.headerSize, count: used)
    let claimed = min(Int(m.load(UInt32.self, at: TraceFormat.ringsClaimed)), Self.rings)
    var rings: [(header: [UInt8], slots: [UInt8])] = []
    for i in 0..<claimed {
      let at = Self.ringsOffset + i * Self.ringSize
      rings.append((m.read(at: at, count: TraceFormat.ringHeaderSize),
                    unsafe Self.slots(m.address + at + TraceFormat.ringHeaderSize, size: Self.ringSize - TraceFormat.ringHeaderSize)))
    }
    var file = header
    return Self.assemble(&file, strings: strings, rings: rings)
  }

  /// The slots a ring at `ring` (`size` bytes) holds, oldest first, read
  /// as any reader reads them.
  @unsafe
  static func slots(_ ring: UnsafeMutableRawPointer, size: Int) -> [UInt8] {
    guard var reader = unsafe NativeRing(attaching: ring, size: size, producer: false, slotSize: TraceFormat.slotSize,
                                         format: TraceFormat.ringFormat, flags: RingLayout.overwrite)
    else { return [] }
    var out: [UInt8] = []
    var slot = InlineArray<5, UInt64>(repeating: 0)
    var dropped: UInt64 = 0
    while unsafe withUnsafeMutableBytes(of: &slot, { unsafe reader.read(to: $0.baseAddress!, dropped: &dropped) }) {
      unsafe withUnsafeBytes(of: &slot) { unsafe out.append(contentsOf: $0) }
    }
    return out
  }

  /// `header` with the layout rewritten for `strings` and `rings`, each ring
  /// a trace ring holding its slots from the start, in a one ring of a
  /// capacity that fits them all.
  static func assemble(_ header: inout [UInt8], strings: [UInt8], rings: [(header: [UInt8], slots: [UInt8])])
    -> [UInt8]
  {
    var capacity = 1
    for r in rings { while capacity < r.slots.count / TraceFormat.slotSize { capacity <<= 1 } }
    let ringBytes = RingLayout.size(slotSize: TraceFormat.slotSize, count: capacity)!
    let ringSize = TraceFormat.ringHeaderSize + ringBytes
    let stringsSize = (strings.count + 3) & ~3
    put(&header, UInt32(rings.count), TraceFormat.ringCount)
    put(&header, UInt32(rings.count), TraceFormat.ringsClaimed)
    put(&header, UInt64(ringSize), TraceFormat.ringSize)
    put(&header, UInt64(TraceFormat.headerSize), TraceFormat.stringsOffset)
    put(&header, UInt64(stringsSize), TraceFormat.stringsSize)
    put(&header, UInt64(strings.count), TraceFormat.stringsUsed)
    put(&header, UInt64(TraceFormat.headerSize + stringsSize), TraceFormat.ringsOffset)
    var file = header
    file += strings
    file += [UInt8](repeating: 0, count: stringsSize - strings.count)
    let memory = UnsafeMutableRawPointer.allocate(byteCount: ringBytes, alignment: 128)
    defer { unsafe memory.deallocate() }
    for r in rings {
      var h = r.header
      put(&h, UInt32(0), TraceFormat.ringMode)  // read from the start: no wrap
      file += h
      // A fresh ring, written slot by slot (each takes its new sequence).
      unsafe memory.initializeMemory(as: UInt8.self, repeating: 0, count: ringBytes)
      guard unsafe NativeRing.create(memory, size: ringBytes, slotSize: TraceFormat.slotSize, count: capacity,
                                     format: TraceFormat.ringFormat, flags: RingLayout.overwrite),
        var writer = unsafe NativeRing(attaching: memory, size: ringBytes, producer: true,
                                       slotSize: TraceFormat.slotSize, format: TraceFormat.ringFormat,
                                       flags: RingLayout.overwrite)
      else { continue }
      unsafe r.slots.withUnsafeBytes { b in
        for i in 0..<(b.count / TraceFormat.slotSize) {
          unsafe writer.write(from: b.baseAddress! + i * TraceFormat.slotSize)
        }
      }
      unsafe file += [UInt8](UnsafeRawBufferPointer(start: memory, count: ringBytes))
    }
    return file
  }

  // MARK: Bytes

  static func put<T: FixedWidthInteger>(_ bytes: inout [UInt8], _ v: T, _ at: Int) {
    for i in 0..<MemoryLayout<T>.size { bytes[at + i] = UInt8(truncatingIfNeeded: v >> (8 * i)) }
  }

  static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)

  /// RFC 4648 base64, padded.
  static func base64(_ bytes: ArraySlice<UInt8>) -> String {
    var out: [UInt8] = []
    var i = bytes.startIndex
    while i < bytes.endIndex {
      let n = min(3, bytes.endIndex - i)
      var v = UInt32(bytes[i]) << 16
      if n > 1 { v |= UInt32(bytes[i + 1]) << 8 }
      if n > 2 { v |= UInt32(bytes[i + 2]) }
      out.append(alphabet[Int(v >> 18 & 63)])
      out.append(alphabet[Int(v >> 12 & 63)])
      out.append(n > 1 ? alphabet[Int(v >> 6 & 63)] : UInt8(ascii: "="))
      out.append(n > 2 ? alphabet[Int(v & 63)] : UInt8(ascii: "="))
      i += n
    }
    return String(decoding: out, as: UTF8.self)
  }
}
