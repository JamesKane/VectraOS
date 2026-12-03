// SPDX-License-Identifier: BSD-3-Clause

// A session's page tables and address map (linlon-vpu 02): two levels of 1024
// 32-bit entries over 4 KiB pages, the firmware's 32-bit addresses to 40-bit
// physical ones. The format is its own (entries of 32 bits, the page frame in
// bits 29:2, the attribute in 31:30 and the access in 1:0), so lib/pagetables'
// builder, whose entries are 64 bits, doesn't serve it.

/// An entry's attribute (02 section 2.2.3).
public enum VPUMemoryAttribute: UInt32, Sendable {
  case privateMemory = 0
  case sharedCoherent = 1
  case sharedReadOnly = 2
  case sharedReadWrite = 3
}

/// An entry's access (02 section 2.2.3).
public enum VPUAccess: UInt32, Sendable {
  case none = 0
  case readOnly = 1
  case executable = 2
  case readWrite = 3
}

public enum VPUPageTableEntry {
  /// `(ATTR << 30) | ((PA >> 12) << 2) | AP`; an entry of all zeroes is invalid.
  public static func make(physical: UInt64, attribute: VPUMemoryAttribute, access: VPUAccess) -> UInt32 {
    (attribute.rawValue << 30) | (UInt32(truncatingIfNeeded: physical >> 12) & 0x0FFF_FFFF) << 2 | access.rawValue
  }

  /// The physical address an entry names.
  public static func physical(_ entry: UInt32) -> UInt64 { UInt64(entry >> 2 & 0x0FFF_FFFF) << 12 }

  /// The value `MMU_CTRL` takes for a session whose level-1 table is at `root` (02 section 2.2.4).
  public static func rootDescriptor(root: UInt64) -> UInt32 { make(physical: root, attribute: .privateMemory, access: .readWrite) }

  /// The level-1 entry that names a level-2 table (02 section 2.2.3: attribute 0, access 1).
  public static func link(table: UInt64) -> UInt32 { make(physical: table, attribute: .privateMemory, access: .readOnly) }

  /// A table's physical address must fit the entry: 40 bits, page aligned.
  public static func fits(_ physical: UInt64) -> Bool { physical & 0xFFF == 0 && physical >> 40 == 0 }
}

/// The firmware's address map (02 section 2.3), by the protocol's major version.
public enum VPUAddressMap {
  public static let messagesToFirmware: UInt32 = 0x1007_9000
  public static let messagesFromFirmware: UInt32 = 0x1007_A000
  public static let inputToFirmware: UInt32 = 0x1007_B000
  public static let inputFromFirmware: UInt32 = 0x1007_C000
  public static let outputToFirmware: UInt32 = 0x1007_D000
  public static let outputFromFirmware: UInt32 = 0x1007_E000
  public static let rpc: UInt32 = 0x1007_F000
  public static let printBuffer: UInt32 = 0x1010_0000
  public static let printBufferSize = 512 * 1024
  /// The seven communication pages in order.
  public static let communicationPages: [UInt32] = [
    messagesToFirmware, messagesFromFirmware, inputToFirmware, inputFromFirmware, outputToFirmware, outputFromFirmware, rpc,
  ]

  /// Instance `n`'s base (core n's copy of the firmware).
  public static func instanceBase(_ n: Int, protocolMajor: Int) -> UInt32 {
    if n == 0 { return 0 }
    if protocolMajor >= 3 { return 0x0100_0000 * UInt32(n) }
    return 0x8000_0000 + 0x1000_0000 * UInt32(n - 1)
  }

  /// The region 0 (bitstream) and region 1 (frame buffer) the firmware's allocations and the host's buffers go in.
  public static func region(_ index: Int, protocolMajor: Int) -> (start: UInt32, end: UInt32)? {
    switch (index, protocolMajor >= 3) {
    case (0, true): return (0x2000_0000, 0x6FFF_FFFF)
    case (1, true): return (0x7000_0000, 0xEFFF_FFFF)
    case (0, false): return (0x2000_0000, 0x4FFF_FFFF)
    case (1, false): return (0x5000_0000, 0x7FFF_FFFF)
    default: return nil
    }
  }
}

/// Where the tables' pages come from: zeroed, page aligned, below 2^40, reached by the CPU at `address`.
public protocol VPUTableMemory {
  mutating func allocateTable() -> (physical: UInt64, address: UInt)?
}

public enum VPUMapError: Error, Equatable, Sendable, CustomStringConvertible {
  case unaligned(UInt32)
  case outOfTableMemory
  case alreadyMapped(UInt32)
  case physicalTooWide(UInt64)

  public var description: String {
    switch self {
    case .unaligned(let v): return "address \(vpuHex(UInt64(v))) is not page aligned"
    case .outOfTableMemory: return "out of table pages"
    case .alreadyMapped(let v): return "address \(vpuHex(UInt64(v))) is already mapped"
    case .physicalTooWide(let p): return "physical \(vpuHex(p)) is not a page below 2^40"
    }
  }
}

/// A session's two-level table, built in memory its `VPUTableMemory` gives. The CPU writes entries through the
/// addresses the memory gives; cleaning them for a non-coherent engine is the memory's (it is write-combining).
public struct VPUPageTable<Memory: VPUTableMemory> {
  public var memory: Memory
  public let rootPhysical: UInt64
  let rootAddress: UInt
  /// Level-2 tables made: (level-1 index, physical, CPU address).
  var tables: [(index: Int, physical: UInt64, address: UInt)] = []
  public private(set) var mappedPages = 0

  public init(memory: Memory) throws(VPUMapError) {
    var memory = memory
    guard let root = memory.allocateTable() else { throw .outOfTableMemory }
    guard VPUPageTableEntry.fits(root.physical) else { throw .physicalTooWide(root.physical) }
    self.memory = memory
    rootPhysical = root.physical
    rootAddress = root.address
  }

  public var tableCount: Int { 1 + tables.count }

  @unsafe func slot(_ address: UInt, _ index: Int) -> UnsafeMutablePointer<UInt32> {
    unsafe UnsafeMutablePointer<UInt32>(bitPattern: address + UInt(index) * 4)!
  }

  /// Maps the page at `virtual` to the page at `physical`.
  public mutating func map(virtual: UInt32, physical: UInt64, attribute: VPUMemoryAttribute, access: VPUAccess) throws(VPUMapError) {
    guard virtual & 0xFFF == 0 else { throw .unaligned(virtual) }
    guard VPUPageTableEntry.fits(physical)
    else { throw .physicalTooWide(physical) }
    let l1 = Int(virtual >> 22)
    var l2Address: UInt = 0
    var found = false
    for t in tables where t.index == l1 {
      l2Address = t.address
      found = true
    }
    if !found {
      guard let table = memory.allocateTable() else { throw .outOfTableMemory }
      guard VPUPageTableEntry.fits(table.physical) else { throw .physicalTooWide(table.physical) }
      tables.append((l1, table.physical, table.address))
      unsafe slot(rootAddress, l1).pointee = VPUPageTableEntry.link(table: table.physical)
      l2Address = table.address
    }
    let p = unsafe slot(l2Address, Int(virtual >> 12 & 0x3FF))
    guard unsafe p.pointee == 0 else { throw .alreadyMapped(virtual) }
    unsafe p.pointee = VPUPageTableEntry.make(physical: physical, attribute: attribute, access: access)
    mappedPages += 1
  }

  /// Maps `pages` consecutive pages from `virtual` to the consecutive pages from `physical`.
  public mutating func map(
    virtual: UInt32, physical: UInt64, pages: Int, attribute: VPUMemoryAttribute, access: VPUAccess
  ) throws(VPUMapError) {
    for i in 0..<pages {
      try map(virtual: virtual + UInt32(i) * 4096, physical: physical + UInt64(i) * 4096, attribute: attribute, access: access)
    }
  }

  /// The entry for `virtual`, or nil if no table covers it or it is unmapped.
  public func entry(virtual: UInt32) -> UInt32? {
    let l1 = Int(virtual >> 22)
    for t in tables where t.index == l1 {
      let e = unsafe slot(t.address, Int(virtual >> 12 & 0x3FF)).pointee
      return e == 0 ? nil : e
    }
    return nil
  }

  /// Removes the mapping of `virtual`; true if there was one.
  public mutating func unmap(virtual: UInt32) -> Bool {
    let l1 = Int(virtual >> 22)
    for t in tables where t.index == l1 {
      let p = unsafe slot(t.address, Int(virtual >> 12 & 0x3FF))
      if unsafe p.pointee == 0 { return false }
      unsafe p.pointee = 0
      mappedPages -= 1
      return true
    }
    return false
  }
}

/// The next-fit allocator of one region's virtual addresses (02 section 2.5): aligned, wrapping at the end; the
/// caller says what is in use.
public struct VPUVARegion: Sendable {
  public let start: UInt32
  public let end: UInt32  // the last address of the region
  public private(set) var cursor: UInt32
  /// (start, length) of the ranges handed out.
  var used: [(UInt32, UInt32)] = []

  public init(start: UInt32, end: UInt32) {
    self.start = start
    self.end = end
    cursor = start
  }

  /// A range of `length` bytes (rounded up to pages) aligned to `alignment` (at least 4 KiB), or nil.
  public mutating func allocate(length: UInt32, alignment: UInt32 = 4096) -> UInt32? {
    let align = max(alignment, 4096)
    let size = (length &+ 4095) & ~4095
    if size == 0 { return nil }
    var from = cursor
    for _ in 0..<2 {
      var candidate = (from &+ align &- 1) & ~(align &- 1)
      while UInt64(candidate) + UInt64(size) - 1 <= UInt64(end) {
        if let hit = overlap(candidate, size) {
          candidate = (hit &+ align &- 1) & ~(align &- 1)
          if candidate == 0 { break }
          continue
        }
        used.append((candidate, size))
        cursor = candidate &+ size
        return candidate
      }
      from = start
    }
    return nil
  }

  /// The end of a used range that `[at, at + size)` overlaps, or nil.
  func overlap(_ at: UInt32, _ size: UInt32) -> UInt32? {
    for (s, n) in used where UInt64(at) < UInt64(s) + UInt64(n) && UInt64(s) < UInt64(at) + UInt64(size) { return s + n }
    return nil
  }

  /// Gives back the range that starts at `address`; its length, or nil if none does.
  public mutating func free(_ address: UInt32) -> UInt32? {
    guard let i = used.firstIndex(where: { $0.0 == address }) else { return nil }
    let n = used[i].1
    used.remove(at: i)
    return n
  }

  public func length(of address: UInt32) -> UInt32? { used.first(where: { $0.0 == address })?.1 }

  /// Starts the search again from the region's start (02 section 2.5, after new sequence parameters).
  public mutating func rewind() { cursor = start }
}
