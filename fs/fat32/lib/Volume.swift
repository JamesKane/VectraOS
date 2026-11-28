// SPDX-License-Identifier: BSD-3-Clause

// A FAT32 volume: its boot sector and FSInfo, the FAT through a cache whose
// writes go to both copies in an order the caller controls, and clusters
// (D132, D186). The operations on files and directories are in Files.swift
// and Directory.swift.
//
// Writes are ordered with the device's `flush` as the barrier, as D186
// says: new data first, then the FAT that makes it reachable, then the
// directory entry that names it; and the other way round for what is let
// go (the entry first, then the FAT). The volume's dirty bit (FAT entry
// 1) is cleared before the first write and set again by `sync`, so a
// volume a power cut found mid-write is known to be (its FSInfo not
// believed).

/// Where in a file's cluster chain the last read or write ended, so that
/// the next starts there and not at the head. Cleared when the chain's
/// head or length changes.
public struct ChainHint: Equatable, Sendable {
  var index = -1
  var cluster: UInt32 = 0
  public init() {}
}

struct FatSector {
  var number: UInt32
  var data: [UInt8]
  var dirty: Bool
}

public struct Volume<D: FatDevice> {
  public var device: D
  public let readOnly: Bool
  public let bytesPerSector: Int
  let sectorsPerCluster: Int
  public let clusterBytes: Int
  let reserved: Int
  let fatCount: Int
  let fatSectors: Int
  /// Data clusters: numbered from 2.
  public let clusterCount: UInt32
  public let rootCluster: UInt32
  let fsInfoSector: Int
  let mirrored: Bool
  let activeFat: Int
  /// The byte offset of cluster 2.
  let dataStart: UInt64
  public internal(set) var label: [UInt8]
  public let volumeID: UInt32
  /// Free clusters, if known (FSInfo's count when the volume was clean).
  var freeCount: UInt32?
  var nextFree: UInt32 = 2
  /// The volume was not marked clean when it was mounted.
  public let wasDirty: Bool
  var markedDirty = false
  var fatSlots = [FatSector?](repeating: nil, count: Volume.slots)
  static var slots: Int { 128 }
  /// New clusters a single ordered step takes.
  static var stepClusters: Int { 2048 }

  static func rawRead(_ d: inout D, _ offset: UInt64, _ count: Int) throws(FatError) -> [UInt8] {
    let ss = UInt64(d.sectorSize)
    guard count >= 0, offset + UInt64(count) <= d.byteCount else { throw .io }
    if count == 0 { return [] }
    let start = offset / ss * ss
    let end = (offset + UInt64(count) + ss - 1) / ss * ss
    let bytes = try d.read(at: start, count: Int(end - start))
    guard bytes.count == Int(end - start) else { throw .io }
    if start == offset && end - start == UInt64(count) { return bytes }
    let from = Int(offset - start)
    return Array(bytes[from..<(from + count)])
  }

  static func rawWrite(_ d: inout D, _ offset: UInt64, _ bytes: [UInt8]) throws(FatError) {
    let ss = UInt64(d.sectorSize)
    guard offset + UInt64(bytes.count) <= d.byteCount else { throw .io }
    if bytes.isEmpty { return }
    let start = offset / ss * ss
    let end = (offset + UInt64(bytes.count) + ss - 1) / ss * ss
    if start == offset && end - start == UInt64(bytes.count) {
      try d.write(at: offset, bytes)
      return
    }
    var buffer = try d.read(at: start, count: Int(end - start))
    guard buffer.count == Int(end - start) else { throw .io }
    let from = Int(offset - start)
    for i in 0..<bytes.count { buffer[from + i] = bytes[i] }
    try d.write(at: start, buffer)
  }

  mutating func read(_ offset: UInt64, _ count: Int) throws(FatError) -> [UInt8] {
    try Volume.rawRead(&device, offset, count)
  }

  mutating func write(_ offset: UInt64, _ bytes: [UInt8]) throws(FatError) {
    try Volume.rawWrite(&device, offset, bytes)
  }

  mutating func flush() throws(FatError) { try device.flush() }

  /// Mounts the volume on `device`: its boot sector checked as the FAT32
  /// specification says, a FAT12, FAT16 or exFAT volume refused with
  /// `notFat32`.
  public init(_ device: D, readOnly: Bool = false) throws(FatError) {
    var d = device
    let boot = try Volume.rawRead(&d, 0, 512)
    guard boot[510] == 0x55, boot[511] == 0xAA else { throw .notFat32 }
    let bps = Int(le16(boot, 11)), spc = Int(boot[13]), reserved = Int(le16(boot, 14)), nfats = Int(boot[16])
    guard bps == 512 || bps == 1024 || bps == 2048 || bps == 4096, spc >= 1, spc <= 128, spc & (spc - 1) == 0,
      reserved >= 1, nfats >= 1, nfats <= 2
    else { throw .notFat32 }
    guard le16(boot, 17) == 0, le16(boot, 19) == 0, le16(boot, 22) == 0 else { throw .notFat32 }
    let total = UInt64(le32(boot, 32)), fatSize = Int(le32(boot, 36))
    guard fatSize > 0, le16(boot, 42) == 0 else { throw .notFat32 }
    guard total * UInt64(bps) <= d.byteCount else { throw .corrupt }
    let dataSectors = Int64(total) - Int64(reserved) - Int64(nfats * fatSize)
    guard dataSectors > 0 else { throw .corrupt }
    let clusters = UInt64(dataSectors) / UInt64(spc)
    guard clusters >= 65_525 else { throw .notFat32 }
    guard clusters <= 0x0FFF_FFF5 else { throw .corrupt }
    guard fatSize * bps / 4 >= Int(clusters) + 2 else { throw .corrupt }
    let root = le32(boot, 44)
    guard root >= 2, UInt64(root) < clusters + 2 else { throw .corrupt }
    let flags = le16(boot, 40)

    let mirrored = flags & 0x80 == 0
    let activeFat = Int(flags & 0x0F) < nfats ? Int(flags & 0x0F) : 0
    // The FAT's second entry says whether it was left clean.
    let entry1 = le32(try Volume.rawRead(&d, UInt64(reserved * bps + 4 + (mirrored ? 0 : activeFat * fatSize * bps)), 4), 0)
    let dirty = entry1 & 0x0800_0000 == 0 || entry1 & 0x0400_0000 == 0
    let info = Int(le16(boot, 48))
    let fsInfo = info >= 1 && info < reserved ? info : 0
    var knownFree: UInt32? = nil
    var hint: UInt32 = 2
    if !dirty, fsInfo != 0 {
      let sector = try Volume.rawRead(&d, UInt64(fsInfo * bps), 512)
      if le32(sector, 0) == 0x4161_5252, le32(sector, 484) == 0x6141_7272, le32(sector, 508) == 0xAA55_0000 {
        let free = le32(sector, 488), next = le32(sector, 492)
        if UInt64(free) <= clusters { knownFree = free }
        if next >= 2 && UInt64(next) < clusters + 2 { hint = next }
      }
    }

    self.device = d
    self.readOnly = readOnly
    bytesPerSector = bps
    sectorsPerCluster = spc
    clusterBytes = bps * spc
    self.reserved = reserved
    fatCount = nfats
    fatSectors = fatSize
    clusterCount = UInt32(clusters)
    rootCluster = root
    fsInfoSector = fsInfo
    self.mirrored = mirrored
    self.activeFat = activeFat
    dataStart = UInt64(reserved + nfats * fatSize) * UInt64(bps)
    volumeID = boot[66] == 0x29 || boot[66] == 0x28 ? le32(boot, 67) : 0
    label = []
    if boot[66] == 0x29 {
      var end = 11
      while end > 0, boot[71 + end - 1] == 0x20 { end -= 1 }
      label = Array(boot[71..<(71 + end)])
    }
    wasDirty = dirty
    freeCount = knownFree
    nextFree = hint
  }

  // MARK: The FAT

  func copies() -> [Int] { mirrored ? Array(0..<fatCount) : [activeFat] }

  func fatOffset(copy: Int, sector: UInt32) -> UInt64 {
    UInt64(reserved + copy * fatSectors + Int(sector)) * UInt64(bytesPerSector)
  }

  mutating func fatLoad(_ n: UInt32) throws(FatError) -> Int {
    guard Int(n) < fatSectors else { throw .corrupt }
    let slot = Int(n) % Volume.slots
    if let s = fatSlots[slot] {
      if s.number == n { return slot }
      if s.dirty { try writeFatSector(s) }
    }
    let data = try read(fatOffset(copy: mirrored ? 0 : activeFat, sector: n), bytesPerSector)
    fatSlots[slot] = FatSector(number: n, data: data, dirty: false)
    return slot
  }

  mutating func writeFatSector(_ s: FatSector) throws(FatError) {
    for copy in copies() { try write(fatOffset(copy: copy, sector: s.number), s.data) }
  }

  /// Every changed FAT sector written, the first copy whole before the
  /// second.
  mutating func writeFat() throws(FatError) {
    for copy in copies() {
      for i in 0..<Volume.slots {
        if let s = fatSlots[i], s.dirty { try write(fatOffset(copy: copy, sector: s.number), s.data) }
      }
    }
    for i in 0..<Volume.slots where fatSlots[i]?.dirty == true { fatSlots[i]!.dirty = false }
  }

  mutating func fatEntry(_ cluster: UInt32) throws(FatError) -> UInt32 {
    let byte = Int(cluster) * 4
    let slot = try fatLoad(UInt32(byte / bytesPerSector))
    return le32(fatSlots[slot]!.data, byte % bytesPerSector) & 0x0FFF_FFFF
  }

  /// Sets entry `cluster` in the cache (its top four bits kept); written by
  /// `writeFat`.
  mutating func fatSet(_ cluster: UInt32, _ value: UInt32) throws(FatError) {
    let byte = Int(cluster) * 4
    let slot = try fatLoad(UInt32(byte / bytesPerSector))
    let at = byte % bytesPerSector
    let old = le32(fatSlots[slot]!.data, at)
    put32(&fatSlots[slot]!.data, at, (old & 0xF000_0000) | (value & 0x0FFF_FFFF))
    fatSlots[slot]!.dirty = true
  }

  /// The cluster after `c` in its chain, nil at the end.
  mutating func next(_ c: UInt32) throws(FatError) -> UInt32? {
    guard c >= 2, c < clusterCount + 2 else { throw .corrupt }
    let v = try fatEntry(c)
    if v >= 0x0FFF_FFF8 { return nil }
    guard v >= 2, v < clusterCount + 2 else { throw .corrupt }
    return v
  }

  /// The whole chain from `first`; a loop or a free entry in it is `corrupt`.
  mutating func chain(_ first: UInt32) throws(FatError) -> [UInt32] {
    var out: [UInt32] = []
    var c = first
    while true {
      out.append(c)
      guard out.count <= Int(clusterCount) else { throw .corrupt }
      guard let n = try next(c) else { return out }
      c = n
    }
  }

  /// The cluster `index` places down the chain from `first`, starting at
  /// `hint` when it is behind.
  mutating func locate(_ first: UInt32, _ index: Int, _ hint: inout ChainHint) throws(FatError) -> UInt32 {
    guard first >= 2, first < clusterCount + 2 else { throw .corrupt }
    var i = 0, c = first
    if hint.index >= 0, hint.index <= index, hint.cluster >= 2 {
      i = hint.index
      c = hint.cluster
    }
    while i < index {
      guard let n = try next(c) else { throw .corrupt }
      c = n
      i += 1
    }
    hint = ChainHint()
    hint.index = i
    hint.cluster = c
    return c
  }

  func clusterOffset(_ c: UInt32) -> UInt64 { dataStart + UInt64(c - 2) * UInt64(clusterBytes) }

  /// `count` free clusters, marked in use (end of chain) in the cache and
  /// chained in the order given; none if there aren't that many.
  mutating func allocate(_ count: Int) throws(FatError) -> [UInt32] {
    var found: [UInt32] = []
    found.reserveCapacity(count)
    var c = nextFree >= 2 && nextFree < clusterCount + 2 ? nextFree : 2
    var scanned: UInt32 = 0
    while found.count < count, scanned < clusterCount {
      if try fatEntry(c) == 0 {
        try fatSet(c, 0x0FFF_FFFF)
        found.append(c)
      }
      c += 1
      if c >= clusterCount + 2 { c = 2 }
      scanned += 1
    }
    guard found.count == count else {
      for f in found { try fatSet(f, 0) }
      throw .noSpace
    }
    nextFree = c
    if let n = freeCount { freeCount = n >= UInt32(count) ? n - UInt32(count) : 0 }
    for i in 0..<count where i + 1 < count { try fatSet(found[i], found[i + 1]) }
    return found
  }

  /// Gives clusters back (in the cache).
  mutating func release(_ clusters: [UInt32]) throws(FatError) {
    for c in clusters { try fatSet(c, 0) }
    if let n = freeCount { freeCount = min(clusterCount, n + UInt32(clusters.count)) }
    if let low = clusters.min(), low < nextFree { nextFree = low }
  }

  // MARK: Dirty bit, FSInfo

  /// Before the first write of a session: the dirty bit (FAT entry 1's
  /// clean-shutdown bit) cleared and made durable.
  mutating func beginWrite() throws(FatError) {
    guard !readOnly else { throw .readOnly }
    if markedDirty { return }
    let byte = 4
    let slot = try fatLoad(UInt32(byte / bytesPerSector))
    let at = byte % bytesPerSector
    let old = le32(fatSlots[slot]!.data, at)
    put32(&fatSlots[slot]!.data, at, old & ~0x0800_0000)
    fatSlots[slot]!.dirty = true
    try writeFat()
    try flush()
    markedDirty = true
  }

  /// Everything written made durable, then the volume marked clean and
  /// FSInfo brought up to date, when the session wrote anything.
  public mutating func sync() throws(FatError) {
    guard markedDirty else { return }
    try writeFat()
    try flush()
    if fsInfoSector != 0 {
      var sector = try read(UInt64(fsInfoSector * bytesPerSector), 512)
      put32(&sector, 0, 0x4161_5252)
      put32(&sector, 484, 0x6141_7272)
      put32(&sector, 488, wasDirty && freeCount == nil ? 0xFFFF_FFFF : (freeCount ?? 0xFFFF_FFFF))
      put32(&sector, 492, nextFree)
      put32(&sector, 508, 0xAA55_0000)
      try write(UInt64(fsInfoSector * bytesPerSector), sector)
    }
    let byte = 4
    let slot = try fatLoad(UInt32(byte / bytesPerSector))
    let at = byte % bytesPerSector
    let old = le32(fatSlots[slot]!.data, at)
    put32(&fatSlots[slot]!.data, at, old | 0x0800_0000 | 0x0400_0000)
    fatSlots[slot]!.dirty = true
    try writeFat()
    try flush()
    markedDirty = false
  }

  /// Free space in bytes; the FAT is counted if FSInfo couldn't be believed.
  public mutating func freeBytes() throws(FatError) -> UInt64 {
    if freeCount == nil {
      var n: UInt32 = 0
      var c: UInt32 = 2
      while c < clusterCount + 2 {
        if try fatEntry(c) == 0 { n += 1 }
        c += 1
      }
      freeCount = n
    }
    return UInt64(freeCount!) * UInt64(clusterBytes)
  }

  public var totalBytes: UInt64 { UInt64(clusterCount) * UInt64(clusterBytes) }
}
