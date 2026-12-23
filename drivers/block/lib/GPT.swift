// SPDX-License-Identifier: BSD-3-Clause

// A disk's GUID partition table (UEFI 2.10 §5.3), read and written: the one
// reader and writer, shared by the block class (sd(3) names a disk's
// partitions from it, `disk` edits it on the device) and the host (`vx
// disk` makes a disk image's, `vx fsck` reads it).
//
//   GPT.table      a new table: the protective MBR, the primary header and
//                  its entries, the partitions on 1 MiB boundaries, and the
//                  backup entries and header at the disk's end
//   GPT.Table      a table read as it is, edited in place and written back:
//                  an entry it doesn't change keeps every byte (its unique
//                  GUID, attributes and any bytes past the 128 UEFI defines),
//                  and a partition is never moved or resized
//
// No Foundation, no allocation beyond arrays: it builds for tier 0.

import Node

public enum GPT {
  /// A new image's sector size; a `Table` is read at the disk's own.
  public static let sectorSize = 512
  public static let entries = 128
  public static let entrySize = 128
  /// Partitions start on, and free space is offered in, 1 MiB.
  public static let alignment: UInt64 = 1 << 20
  /// An EFI system partition's type (C12A7328-F81F-11D2-BA4B-00A0C93EC93B),
  /// as the table stores a GUID: its first three fields little-endian.
  public static let efiType: [UInt8] = [0x28, 0x73, 0x2A, 0xC1, 0x1F, 0xF8, 0xD2, 0x11,
                                        0xBA, 0x4B, 0x00, 0xA0, 0xC9, 0x3E, 0xC9, 0x3B]
  /// Taisce's partitions' type: a GUID of VectraOS's own
  /// (4b7e1c5a-3d0e-9a4f-8c21-560bd739e412).
  public static let taisceType: [UInt8] = [0x5A, 0x1C, 0x7E, 0x4B, 0x0E, 0x3D, 0x4F, 0x9A,
                                           0x8C, 0x21, 0x56, 0x0B, 0xD7, 0x39, 0xE4, 0x12]
  static let signature: [UInt8] = Array("EFI PART".utf8)

  public struct Partition: Equatable, Sendable {
    public var name: String
    /// Its sectors: nil for the rest of the disk (the last only).
    public var sectors: UInt64?
    public var type: [UInt8]
    public init(name: String, sectors: UInt64?, type: [UInt8] = GPT.taisceType) {
      self.name = name
      self.sectors = sectors
      self.type = type
    }
  }

  public struct LaidOut: Equatable, Sendable {
    public var name: String
    public var first: UInt64
    /// Its last sector, included, as GPT counts.
    public var last: UInt64
  }

  public struct Failure: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(description: String) { self.description = description }
  }

  // MARK: A new table

  /// Where each partition goes on a disk of `sectors`.
  public static func layout(_ parts: [Partition], sectors: UInt64, sectorSize: Int = GPT.sectorSize)
    throws(Failure) -> [LaidOut]
  {
    let align = alignment / UInt64(sectorSize)
    let tableSectors = tableSectors(count: entries, entrySize: entrySize, sectorSize: sectorSize)
    guard sectors > align + tableSectors + 1 else { throw Failure(description: "a disk too small for a table") }
    guard parts.count <= entries else { throw Failure(description: "more than \(entries) partitions") }
    let end = sectors - tableSectors - 1  // the backup's entries start here
    var at: UInt64 = align
    var out: [LaidOut] = []
    for (i, p) in parts.enumerated() {
      guard (1...36).contains(utf16(p.name).count) else {
        throw Failure(description: "a partition's name is 1 to 36 characters: '\(p.name)'")
      }
      let n: UInt64
      if let s = p.sectors {
        n = s
      } else {
        guard i == parts.count - 1 else { throw Failure(description: "only the last partition takes the rest") }
        n = end > at ? end - at : 0
      }
      guard n > 0, at <= end, n <= end - at else { throw Failure(description: "'\(p.name)' doesn't fit") }
      out.append(LaidOut(name: p.name, first: at, last: at + n - 1))
      at = (at + n + align - 1) / align * align
    }
    return out
  }

  /// The table's sectors for `parts` on a disk of `sectors`: each write's
  /// offset in bytes and its bytes. `guid` makes each new GUID (the
  /// disk's, then each partition's).
  public static func table(_ parts: [Partition], sectors: UInt64, sectorSize: Int = GPT.sectorSize,
                           guid: () -> [UInt8]) throws(Failure) -> [(offset: UInt64, bytes: [UInt8])]
  {
    let laid = try layout(parts, sectors: sectors, sectorSize: sectorSize)
    let tableSectors = tableSectors(count: entries, entrySize: entrySize, sectorSize: sectorSize)
    let disk = guid()
    var table = [UInt8](repeating: 0, count: Int(tableSectors) * sectorSize)
    for (i, (p, l)) in zip(parts, laid).enumerated() {
      let e = i * entrySize
      table.replaceSubrange(e..<(e + 16), with: p.type)
      table.replaceSubrange((e + 16)..<(e + 32), with: guid())
      put(&table, e + 32, l.first, 8)
      put(&table, e + 40, l.last, 8)
      putName(&table, e, p.name)
    }
    let tableCRC = crc32(table[0..<(entries * entrySize)])
    let last = sectors - 1
    func header(at mine: UInt64, other: UInt64, entriesAt: UInt64) -> [UInt8] {
      var h = [UInt8](repeating: 0, count: sectorSize)
      h.replaceSubrange(0..<8, with: signature)
      put(&h, 8, 0x0001_0000, 4)  // revision 1.0
      put(&h, 12, 92, 4)
      put(&h, 24, mine, 8)
      put(&h, 32, other, 8)
      put(&h, 40, 2 + tableSectors, 8)  // the first usable sector
      put(&h, 48, sectors - tableSectors - 2, 8)  // the last
      h.replaceSubrange(56..<72, with: disk)
      put(&h, 72, entriesAt, 8)
      put(&h, 80, UInt64(entries), 4)
      put(&h, 84, UInt64(entrySize), 4)
      put(&h, 88, UInt64(tableCRC), 4)
      put(&h, 16, UInt64(crc32(h[0..<92])), 4)
      return h
    }
    // The protective MBR: one partition of type 0xEE over the disk.
    var mbr = [UInt8](repeating: 0, count: sectorSize)
    mbr[446 + 4] = 0xEE
    put(&mbr, 446 + 1, 0x000200, 3)  // CHS of sector 1
    put(&mbr, 446 + 5, 0xFFFFFF, 3)
    put(&mbr, 446 + 8, 1, 4)
    put(&mbr, 446 + 12, Swift.min(last, 0xFFFF_FFFF), 4)
    mbr[510] = 0x55
    mbr[511] = 0xAA
    let size = UInt64(sectorSize)
    return [
      (0, mbr),
      (size, header(at: 1, other: last, entriesAt: 2)),
      (2 * size, table),
      ((last - tableSectors) * size, table),
      (last * size, header(at: last, other: 1, entriesAt: last - tableSectors)),
    ]
  }

  // MARK: A table as it is

  /// One partition's entry.
  public struct Entry: Equatable, Sendable {
    /// Its place in the table, from 0.
    public var index: Int
    public var type: [UInt8]
    public var unique: [UInt8]
    public var first: UInt64
    /// Its last sector, included.
    public var last: UInt64
    public var attributes: UInt64
    public var name: String
    public var sectors: UInt64 { last >= first ? GPT.sum(last - first, 1) : 0 }

    /// Whether `other` is the same entry in every field. Tier 0 code uses
    /// this and not `==`, which compares names by Unicode equivalence and
    /// needs tables it doesn't link.
    public func same(_ other: Entry) -> Bool {
      index == other.index && type == other.type && unique == other.unique && first == other.first
        && last == other.last && attributes == other.attributes && NodeIPC.same(name, other.name)
    }
  }

  /// Whether two lists of entries are the same, entry for entry (see `Entry.same`).
  public static func same(_ a: [Entry], _ b: [Entry]) -> Bool {
    guard a.count == b.count else { return false }
    for i in a.indices where !a[i].same(b[i]) { return false }
    return true
  }

  /// A run of free sectors, `last` included.
  public struct Extent: Equatable, Sendable {
    public var first: UInt64
    public var last: UInt64
    public var sectors: UInt64 { last >= first ? GPT.sum(last - first, 1) : 0 }
  }

  /// A disk's table: its header as read, and its entries' sectors. The
  /// edits change entries in these bytes; `writes()` is what puts them,
  /// with their checksums, on the disk.
  public struct Table: Equatable, Sendable {
    public let sectorSize: Int
    public let sectors: UInt64
    var header: [UInt8]
    var raw: [UInt8]
    public let count: Int
    public let entrySize: Int
    public let entriesAt: UInt64
    /// Where the backup's entries are; 0 if the backup header isn't at the
    /// disk's last sector, and the table can't be edited.
    public let backupEntriesAt: UInt64
    /// Read from the backup, the primary failing its checks: served, and
    /// not edited.
    public let fromBackup: Bool

    /// The table at sector 1 of a disk of `sectors` sectors of
    /// `sectorSize` bytes, `read` giving a run of sectors (nil if it
    /// can't); where that one fails its checks, the backup's, from the
    /// header at the disk's last sector. Nil if neither is good: no
    /// header, or a checksum wrong.
    public static func read(sectorSize: Int, sectors: UInt64, _ read: (_ sector: UInt64, _ count: Int) -> [UInt8]?)
      -> Table?
    {
      guard sectorSize >= 512, sectors > 2 else { return nil }
      let primary = copy(at: 1, sectorSize: sectorSize, sectors: sectors, read)
      guard let found = primary ?? copy(at: sectors - 1, sectorSize: sectorSize, sectors: sectors, read) else {
        return nil
      }
      let header = found.header, at = found.at, n = found.tableSectors
      // The backup's entries: where its header, if it's at the last sector
      // and good, says; else just before it, as UEFI lays them.
      var backup: UInt64 = 0
      if primary == nil {
        backup = at
      } else if le(header, 32, 8) == sectors - 1, sectors > n + 3 {
        backup = sectors - 1 - n
        if let b = sealed(sectors - 1, sectorSize: sectorSize, read) {
          let at = le(b, 72, 8)
          if at > 1, at < sectors - 1 - n { backup = at }
        }
      }
      return Table(sectorSize: sectorSize, sectors: sectors, header: header, raw: found.raw, count: found.count,
                   entrySize: found.entrySize, entriesAt: at, backupEntriesAt: backup, fromBackup: primary == nil)
    }

    /// The two copies as they are, each nil if it fails its checks; nil if
    /// both do. `read` answers one, neither, so that a program that must be
    /// sure of a table can hold one against the other.
    public static func copies(sectorSize: Int, sectors: UInt64, _ read: (_ sector: UInt64, _ count: Int) -> [UInt8]?)
      -> (primary: Table?, backup: Table?)?
    {
      guard sectorSize >= 512, sectors > 2 else { return nil }
      let a = copy(at: 1, sectorSize: sectorSize, sectors: sectors, read)
      let b = copy(at: sectors - 1, sectorSize: sectorSize, sectors: sectors, read)
      guard a != nil || b != nil else { return nil }
      func table(_ c: (header: [UInt8], raw: [UInt8], at: UInt64, tableSectors: UInt64, count: Int, entrySize: Int),
                 backupAt: UInt64, fromBackup: Bool) -> Table {
        Table(sectorSize: sectorSize, sectors: sectors, header: c.header, raw: c.raw, count: c.count, entrySize: c.entrySize,
              entriesAt: c.at, backupEntriesAt: backupAt, fromBackup: fromBackup)
      }
      let end = b?.at ?? 0
      return (a.map { table($0, backupAt: end, fromBackup: false) }, b.map { table($0, backupAt: end, fromBackup: true) })
    }

    /// Whether `other` is a copy of this one: the same disk's, with the same
    /// usable sectors and entries, each saying where the other's header is.
    public func holdsTheSame(as other: Table) -> Bool {
      diskGUID == other.diskGUID && firstUsable == other.firstUsable && lastUsable == other.lastUsable && count == other.count
        && entrySize == other.entrySize && raw[0..<(count * entrySize)] == other.raw[0..<(count * entrySize)]
        && le(header, 32, 8) == le(other.header, 24, 8) && le(other.header, 32, 8) == le(header, 24, 8)
    }

    /// The header at `sector`, if its signature and checksum are good.
    static func sealed(_ sector: UInt64, sectorSize: Int, _ read: (UInt64, Int) -> [UInt8]?) -> [UInt8]? {
      guard var header = read(sector, 1), header.count == sectorSize, Array(header[0..<8]) == signature else {
        return nil
      }
      let headerSize = Int(le(header, 12, 4)), headerCRC = UInt32(le(header, 16, 4))
      guard headerSize >= 92, headerSize <= header.count else { return nil }
      header.replaceSubrange(16..<20, with: [0, 0, 0, 0])
      guard crc32(header[0..<headerSize]) == headerCRC else { return nil }
      header.replaceSubrange(16..<20, with: [UInt8(headerCRC & 0xFF), UInt8(headerCRC >> 8 & 0xFF),
                                              UInt8(headerCRC >> 16 & 0xFF), UInt8(headerCRC >> 24)])
      return header
    }

    /// One copy of the table: the header at `sector` and its entries. An
    /// entry array past 1024 entries of 4 KiB, or past the disk, is no
    /// table: what is asked for is what the reader allocates.
    static func copy(at sector: UInt64, sectorSize: Int, sectors: UInt64, _ read: (UInt64, Int) -> [UInt8]?)
      -> (header: [UInt8], raw: [UInt8], at: UInt64, tableSectors: UInt64, count: Int, entrySize: Int)?
    {
      guard let header = sealed(sector, sectorSize: sectorSize, read) else { return nil }
      // A backup says where it is.
      guard sector == 1 || le(header, 24, 8) == sector else { return nil }
      let at = le(header, 72, 8), count = Int(le(header, 80, 4)), size = Int(le(header, 84, 4))
      guard size >= 128, size <= 4096, size & (size - 1) == 0, count > 0, count <= 1024, at > 1, at < sectors else {
        return nil
      }
      let n = tableSectors(count: count, entrySize: size, sectorSize: sectorSize)
      guard n <= sectors - at, let raw = read(at, Int(n)), raw.count == Int(n) * sectorSize,
        crc32(raw[0..<(count * size)]) == UInt32(le(header, 88, 4))
      else { return nil }
      return (header, raw, at, n, count, size)
    }

    /// The first and last sectors partitions may use.
    public var firstUsable: UInt64 { le(header, 40, 8) }
    public var lastUsable: UInt64 { le(header, 48, 8) }
    public var diskGUID: [UInt8] { Array(header[56..<72]) }

    /// What the table must be for an edit: the backup header at the disk's
    /// last sector, the usable range inside the disk and clear of both
    /// copies of the entries.
    public func checkEditable() throws(Failure) {
      let n = GPT.tableSectors(count: count, entrySize: entrySize, sectorSize: sectorSize)
      guard !fromBackup else {
        throw Failure(description: "the primary table is damaged: the backup's is read, and it won't be edited")
      }
      guard le(header, 24, 8) == 1, backupEntriesAt != 0 else {
        throw Failure(description: "the table's backup isn't at the disk's end: it won't be edited")
      }
      guard firstUsable >= entriesAt + n, firstUsable <= lastUsable, lastUsable < backupEntriesAt else {
        throw Failure(description: "the table's usable sectors are wrong: it won't be edited")
      }
    }

    func isUsed(_ i: Int) -> Bool { raw[(i * entrySize)..<(i * entrySize + 16)].contains { $0 != 0 } }

    public func entry(_ i: Int) -> Entry? {
      guard i >= 0, i < count, isUsed(i) else { return nil }
      let e = Array(raw[(i * entrySize)..<(i * entrySize + 128)])
      var units: [UInt16] = []
      for j in 0..<36 {
        let u = UInt16(e[56 + 2 * j]) | UInt16(e[57 + 2 * j]) << 8
        if u == 0 { break }
        units.append(u)
      }
      return Entry(index: i, type: Array(e[0..<16]), unique: Array(e[16..<32]), first: le(e, 32, 8), last: le(e, 40, 8),
                   attributes: le(e, 48, 8), name: String(decoding: units, as: UTF16.self))
    }

    /// The partitions in use, in the table's order.
    public var used: [Entry] {
      var out: [Entry] = []
      for i in 0..<count { if let e = entry(i) { out.append(e) } }
      return out
    }

    /// The free runs of usable sectors, each starting on a 1 MiB boundary
    /// and at least 1 MiB long, in disk order: what no entry covers.
    public func free() -> [Extent] {
      let align = GPT.alignment / UInt64(sectorSize)
      var taken = used.filter { $0.first <= $0.last }.map { ($0.first, $0.last) }
      taken.sort { $0.0 < $1.0 }
      var out: [Extent] = []
      // No further than the disk, whatever the header says.
      let usable = Swift.min(lastUsable, sectors - 1)
      func gap(_ from: UInt64, _ to: UInt64) {
        let start = GPT.sum(from, align - 1) / align * align
        if start <= to, to - start >= align - 1 { out.append(Extent(first: start, last: to)) }
      }
      var cursor = firstUsable
      for (first, last) in taken {
        if first > cursor { gap(cursor, Swift.min(first - 1, usable)) }
        if last >= cursor { cursor = GPT.sum(last, 1) }
      }
      if cursor <= usable { gap(cursor, usable) }
      return out
    }

    // MARK: Edits

    /// Makes a partition in free space: `sectors` of them from the start of
    /// the first free run that holds them (or, with nil, all of the largest
    /// run), or at `at`, which must lie in free space with room.
    @discardableResult
    public mutating func create(name: String, type: [UInt8], sectors want: UInt64?, at start: UInt64? = nil,
                                guid: [UInt8]) throws(Failure) -> Entry
    {
      try checkEditable()
      try GPT.checkName(name)
      guard type.count == 16, type.contains(where: { $0 != 0 }) else {
        throw Failure(description: "a partition's type can't be zero")
      }
      guard guid.count == 16 else { throw Failure(description: "a partition's GUID is 16 bytes") }
      for e in used where NodeIPC.same(e.name, name) {
        throw Failure(description: "there is a partition named '\(name)' already")
      }
      guard let slot = (0..<count).first(where: { !isUsed($0) }) else {
        throw Failure(description: "the table is full: \(count) partitions")
      }
      let runs = free()
      var first: UInt64 = 0, last: UInt64 = 0
      if let start {
        guard let run = runs.first(where: { $0.first <= start && start <= $0.last }) else {
          throw Failure(description: "sector \(start) isn't in free space")
        }
        first = start
        last = want.map { $0 == 0 ? start : GPT.sum(start, $0 - 1) } ?? run.last
        guard want != 0, last >= first, last <= run.last else { throw Failure(description: "no room there for it") }
      } else if let want {
        guard want > 0, let run = runs.first(where: { $0.sectors >= want }) else {
          throw Failure(description: "no free space of \(want) sectors")
        }
        first = run.first
        last = first + want - 1
      } else {
        guard var run = runs.first else { throw Failure(description: "no free space") }
        for r in runs where r.sectors > run.sectors { run = r }
        first = run.first
        last = run.last
      }
      let at = slot * entrySize
      for i in at..<(at + entrySize) { raw[i] = 0 }
      raw.replaceSubrange(at..<(at + 16), with: type)
      raw.replaceSubrange((at + 16)..<(at + 32), with: guid)
      GPT.put(&raw, at + 32, first, 8)
      GPT.put(&raw, at + 40, last, 8)
      GPT.putName(&raw, at, name)
      return entry(slot)!
    }

    /// The entry whose name is `spec`, or number is `#N` (from 1, as sd(3)
    /// numbers `partN`).
    public func find(_ spec: String) throws(Failure) -> Entry {
      let bytes = Array(spec.utf8)
      if bytes.count > 1, bytes[0] == 0x23 {
        var n = 0
        for b in bytes.dropFirst() {
          guard b >= 0x30, b <= 0x39, n < 100_000 else { throw Failure(description: "no partition '\(spec)'") }
          n = n * 10 + Int(b - 0x30)
        }
        guard let e = entry(n - 1) else { throw Failure(description: "no partition '\(spec)'") }
        return e
      }
      var found: Entry?
      for e in used where NodeIPC.same(e.name, spec) {
        guard found == nil else { throw Failure(description: "more than one partition is named '\(spec)': use #N") }
        found = e
      }
      guard let found else { throw Failure(description: "no partition '\(spec)'") }
      return found
    }

    /// Deletes a partition: its entry zeroed. Its sectors aren't touched.
    @discardableResult
    public mutating func delete(_ spec: String) throws(Failure) -> Entry {
      try checkEditable()
      let e = try find(spec)
      for i in (e.index * entrySize)..<((e.index + 1) * entrySize) { raw[i] = 0 }
      return e
    }

    /// Names a partition anew; nothing else about its entry changes.
    @discardableResult
    public mutating func rename(_ spec: String, to name: String) throws(Failure) -> Entry {
      try checkEditable()
      try GPT.checkName(name)
      let e = try find(spec)
      for o in used where o.index != e.index && NodeIPC.same(o.name, name) {
        throw Failure(description: "there is a partition named '\(name)' already")
      }
      let at = e.index * entrySize
      for i in (at + 56)..<(at + 128) { raw[i] = 0 }
      GPT.putName(&raw, at, name)
      return entry(e.index)!
    }

    /// The sectors to write, each its offset in bytes and its bytes, in
    /// two groups: the backup's entries and header, then the primary's.
    /// Each group is made durable before the next is written, so that one
    /// copy is good at every step, the old table or the new.
    public func writes() -> [[(offset: UInt64, bytes: [UInt8])]] {
      let size = UInt64(sectorSize)
      let tableCRC = UInt64(GPT.crc32(raw[0..<(count * entrySize)]))
      let last = sectors - 1
      func seal(_ h: [UInt8]) -> [UInt8] {
        var h = h
        GPT.put(&h, 88, tableCRC, 4)
        GPT.put(&h, 16, 0, 4)
        GPT.put(&h, 16, UInt64(GPT.crc32(h[0..<Int(le(h, 12, 4))])), 4)
        return h
      }
      var backup = header
      GPT.put(&backup, 24, last, 8)
      GPT.put(&backup, 32, 1, 8)
      GPT.put(&backup, 72, backupEntriesAt, 8)
      return [
        [(backupEntriesAt * size, raw), (last * size, seal(backup))],
        [(entriesAt * size, raw), (size, seal(header))],
      ]
    }
  }

  // MARK: Names and GUIDs

  static func tableSectors(count: Int, entrySize: Int, sectorSize: Int) -> UInt64 {
    UInt64((count * entrySize + sectorSize - 1) / sectorSize)
  }

  /// A name as UTF-16 units, as the table holds it.
  public static func utf16(_ name: String) -> [UInt16] {
    var units: [UInt16] = []
    for s in name.unicodeScalars {
      let v = s.value
      if v < 0x10000 {
        units.append(UInt16(v))
      } else {
        units.append(UInt16(0xD800 + ((v - 0x10000) >> 10)))
        units.append(UInt16(0xDC00 + ((v - 0x10000) & 0x3FF)))
      }
    }
    return units
  }

  /// A partition's name: 1 to 36 UTF-16 units, one sd(3) can serve (not
  /// `data` or `ctl`, which it would number).
  public static func checkName(_ name: String) throws(Failure) {
    guard (1...36).contains(utf16(name).count) else {
      throw Failure(description: "a partition's name is 1 to 36 characters: '\(name)'")
    }
    guard NodeIPC.isValidName(name), !NodeIPC.same(name, ".."), !NodeIPC.same(name, "data"), !NodeIPC.same(name, "ctl")
    else { throw Failure(description: "'\(name)' isn't a name a partition can have") }
  }

  /// A GUID's text (`4b7e1c5a-3d0e-9a4f-8c21-560bd739e412`) as the table
  /// stores it: the first three fields little-endian.
  public static func guid(_ text: String) -> [UInt8]? {
    let t = Array(text.utf8)
    guard t.count == 36 else { return nil }
    var digits: [UInt8] = []
    for (i, c) in t.enumerated() {
      if i == 8 || i == 13 || i == 18 || i == 23 {
        guard c == 0x2D else { return nil }
        continue
      }
      switch c {
      case 0x30...0x39: digits.append(c - 0x30)
      case 0x41...0x46: digits.append(c - 0x41 + 10)
      case 0x61...0x66: digits.append(c - 0x61 + 10)
      default: return nil
      }
    }
    let text = (0..<16).map { digits[2 * $0] << 4 | digits[2 * $0 + 1] }
    return Array(text[0..<4].reversed()) + Array(text[4..<6].reversed()) + Array(text[6..<8].reversed()) + Array(text[8..<16])
  }

  /// A GUID as it reads: lower case, the first three fields from their
  /// little-endian bytes.
  public static func text(guid g: [UInt8]) -> String {
    guard g.count == 16 else { return "" }
    let order = [3, 2, 1, 0, -1, 5, 4, -1, 7, 6, -1, 8, 9, -1, 10, 11, 12, 13, 14, 15]
    let hex = Array("0123456789abcdef".utf8)
    var out: [UInt8] = []
    for o in order {
      if o < 0 {
        out.append(0x2D)
      } else {
        out.append(hex[Int(g[o] >> 4)])
        out.append(hex[Int(g[o] & 15)])
      }
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// A partition type, said as `esp` (or `efi`), `taisce`, or a GUID.
  public static func type(named text: String) -> [UInt8]? {
    if NodeIPC.same(text, "esp") || NodeIPC.same(text, "efi") { return efiType }
    if NodeIPC.same(text, "taisce") { return taisceType }
    return guid(text)
  }

  /// A type as it reads: `esp`, `taisce`, or the GUID.
  public static func name(ofType type: [UInt8]) -> String {
    type == efiType ? "esp" : type == taisceType ? "taisce" : text(guid: type)
  }

  /// A random GUID's bytes made a version 4 GUID (RFC 4122's variant).
  public static func random(from bytes: [UInt8]) -> [UInt8] {
    var g = Array(bytes.prefix(16))
    while g.count < 16 { g.append(0) }
    g[6] = g[6] & 0x0F | 0x40
    g[8] = g[8] & 0x3F | 0x80
    return g
  }

  // MARK: Sizes

  /// `a + b`, or the largest count if that is past it: a table's numbers
  /// are the disk's to say.
  public static func sum(_ a: UInt64, _ b: UInt64) -> UInt64 {
    let (n, over) = a.addingReportingOverflow(b)
    return over ? .max : n
  }

  /// `sectors` of `size` bytes, in bytes, or the largest count.
  public static func byteCount(_ sectors: UInt64, _ size: UInt64) -> UInt64 {
    let (n, over) = sectors.multipliedReportingOverflow(by: size)
    return over ? .max : n
  }

  /// A size of bytes: digits, then `K`, `M`, `G` or `T` (binary), or none.
  public static func bytes(_ text: String) -> UInt64? {
    var digits = Array(text.utf8)
    var unit: UInt64 = 1
    if let last = digits.last, last > 0x39 {
      switch last {
      case 0x4B, 0x6B: unit = 1 << 10
      case 0x4D, 0x6D: unit = 1 << 20
      case 0x47, 0x67: unit = 1 << 30
      case 0x54, 0x74: unit = 1 << 40
      default: return nil
      }
      digits.removeLast()
    }
    guard !digits.isEmpty, digits.count <= 15 else { return nil }
    var n: UInt64 = 0
    for d in digits {
      guard d >= 0x30, d <= 0x39 else { return nil }
      n = n * 10 + UInt64(d - 0x30)
    }
    let (product, overflow) = n.multipliedReportingOverflow(by: unit)
    return overflow ? nil : product
  }

  /// Bytes as `16M`, when exact, else as they are.
  public static func sizeText(_ n: UInt64) -> String {
    if n == 0 { return "0" }
    for (unit, letter) in [(UInt64(1) << 40, "T"), (1 << 30, "G"), (1 << 20, "M"), (1 << 10, "K")] where n % unit == 0 {
      return "\(n / unit)\(letter)"
    }
    return "\(n)"
  }

  // MARK: Bytes

  /// A little-endian number of `width` bytes at `at`.
  static func le(_ b: [UInt8], _ at: Int, _ width: Int) -> UInt64 {
    var v: UInt64 = 0
    for i in (0..<width).reversed() { v = v << 8 | UInt64(b[at + i]) }
    return v
  }

  static func put(_ b: inout [UInt8], _ at: Int, _ v: UInt64, _ width: Int) {
    for i in 0..<width { b[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))) }
  }

  /// A name into an entry's 36 UTF-16 units (which must be zero).
  static func putName(_ b: inout [UInt8], _ entry: Int, _ name: String) {
    for (j, u) in utf16(name).prefix(36).enumerated() { put(&b, entry + 56 + 2 * j, UInt64(u), 2) }
  }

  /// CRC-32 (IEEE 802.3, reflected), as GPT's checksums are.
  public static func crc32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for b in bytes {
      crc ^= UInt32(b)
      for _ in 0..<8 { crc = crc & 1 != 0 ? crc >> 1 ^ 0xEDB8_8320 : crc >> 1 }
    }
    return ~crc
  }

  public static func crc32(_ bytes: [UInt8]) -> UInt32 { crc32(bytes[...]) }
}
