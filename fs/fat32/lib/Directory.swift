// SPDX-License-Identifier: BSD-3-Clause

// Directories: 32-byte entries in a cluster chain, a file's short entry
// preceded, when its name needs it, by long-name entries (VFAT), read and
// built here. A directory is read whole (at most 65536 entries, 2 MiB) and
// its entries kept as a list; an entry is named by the directory's first
// cluster and its short entry's index, which never move.

/// A file or directory, as its directory says.
public struct Entry: Equatable, Sendable {
  /// The name, UTF-8: the long name, or the short one as it reads.
  public var name: [UInt8]
  /// The 11-byte short name.
  public var short: [UInt8]
  public var attributes: UInt8
  /// NT's case bits for a short name with no long one (8: base, 16: extension).
  var caseFlags: UInt8
  public var firstCluster: UInt32
  public var size: UInt32
  public var created: FatTime
  public var modified: FatTime
  public var accessed: UInt16
  /// The first cluster of the directory that holds it; 0 for the root.
  public var dir: UInt32
  /// The index of its short entry in that directory.
  public var slot: Int
  /// Its entries in all: the long-name ones and the short.
  var slots: Int
  var hint = ChainHint()

  public var isDirectory: Bool { attributes & 0x10 != 0 }
  public var isReadOnly: Bool { attributes & 0x01 != 0 }
  public var isRoot: Bool { dir == 0 }

  /// The first entry of the set, its long-name entries included.
  var firstSlot: Int { slot - (slots - 1) }

}

/// A directory read whole.
struct DirImage {
  var first: UInt32
  var bytes: [UInt8]
  var clusters: [UInt32]
  var entries: [Entry]
  /// The index of the first never-used entry (or the entry count).
  var end: Int
  var count: Int { bytes.count / 32 }

  func find(_ name: [UInt8]) -> Entry? {
    for e in entries where Names.same(e.name, name) || Names.same(Names.shortName(e.short, flags: 0), name) {
      return e
    }
    return nil
  }

  func taken(_ short: [UInt8]) -> Bool {
    for e in entries where e.short == short { return true }
    return false
  }

  /// The index at which `needed` consecutive entries are free (deleted, or
  /// past the end), possibly past the directory's last entry.
  func freeRun(_ needed: Int) -> Int {
    var run = 0, start = 0
    var i = 0
    while i < end {
      if bytes[i * 32] == 0xE5 {
        if run == 0 { start = i }
        run += 1
        if run == needed { return start }
      } else {
        run = 0
      }
      i += 1
    }
    return run == 0 ? end : start
  }
}

extension Volume {
  public var root: Entry {
    var e = Entry(
      name: [], short: [UInt8](repeating: 0x20, count: 11), attributes: 0x10, caseFlags: 0, firstCluster: rootCluster,
      size: 0, created: FatTime(date: 0x21, time: 0), modified: FatTime(date: 0x21, time: 0), accessed: 0x21, dir: 0,
      slot: -1, slots: 0)
    e.hint = ChainHint()
    return e
  }

  /// A directory's bytes and entries.
  mutating func loadDirectory(_ dir: Entry) throws(FatError) -> DirImage {
    guard dir.isDirectory else { throw .notDirectory }
    let clusters = try chain(dir.firstCluster)
    guard clusters.count * clusterBytes <= 65_536 * 32 else { throw .corrupt }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(clusters.count * clusterBytes)
    var i = 0
    while i < clusters.count {
      var run = 1
      while i + run < clusters.count, clusters[i + run] == clusters[i] + UInt32(run) { run += 1 }
      bytes += try read(clusterOffset(clusters[i]), run * clusterBytes)
      i += run
    }
    var image = DirImage(first: dir.firstCluster, bytes: bytes, clusters: clusters, entries: [], end: bytes.count / 32)
    parse(&image, in: dir)
    return image
  }

  func parse(_ image: inout DirImage, in dir: Entry) {
    let b = image.bytes
    let total = b.count / 32
    var units: [UInt16] = []
    var checksum: UInt8 = 0
    var expected = 0
    var lfnFirst = 0
    var i = 0
    while i < total {
      let o = i * 32
      if b[o] == 0 {
        image.end = i
        return
      }
      if b[o] == 0xE5 {
        expected = 0
        units = []
        i += 1
        continue
      }
      let attr = b[o + 11]
      if attr & 0x3F == 0x0F {
        let ord = Int(b[o])
        if ord & 0x40 != 0 {
          let n = ord & 0x3F
          if n >= 1, n <= 20 {
            units = [UInt16](repeating: 0xFFFF, count: n * 13)
            checksum = b[o + 13]
            expected = n
            lfnFirst = i
          } else {
            expected = 0
            units = []
          }
        }
        if expected > 0, ord & 0x3F == expected, b[o + 13] == checksum {
          let at = (expected - 1) * 13
          var k = 0
          for p in [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30] {
            units[at + k] = le16(b, o + p)
            k += 1
          }
          expected -= 1
        } else {
          expected = 0
          units = []
        }
        i += 1
        continue
      }
      if attr & 0x08 != 0 {
        expected = 0
        units = []
        i += 1
        continue
      }
      if b[o] == 0x2E {
        expected = 0
        units = []
        i += 1
        continue
      }
      let short = Array(b[o..<(o + 11)])
      let flags = b[o + 12] & 0x18
      var name: [UInt8]
      var slots = 1
      if expected == 0, !units.isEmpty, checksum == Names.checksum(short) {
        var end = units.count
        for k in 0..<units.count where units[k] == 0 || units[k] == 0xFFFF {
          end = k
          break
        }
        name = Names.utf8(Array(units[..<end]))
        slots = i - lfnFirst + 1
        units = []
      } else {
        name = Names.shortName(short, flags: flags)
        units = []
      }
      expected = 0
      let hi = UInt32(le16(b, o + 20)), lo = UInt32(le16(b, o + 26))
      var e = Entry(
        name: name, short: short, attributes: attr, caseFlags: flags, firstCluster: hi << 16 | lo,
        size: le32(b, o + 28), created: FatTime(date: le16(b, o + 16), time: le16(b, o + 14), tenths: b[o + 13]),
        modified: FatTime(date: le16(b, o + 24), time: le16(b, o + 22)), accessed: le16(b, o + 18),
        dir: image.first, slot: i, slots: slots)
      if e.isDirectory { e.size = 0 }
      image.entries.append(e)
      i += 1
    }
  }

  /// The 32 bytes of `e`'s short entry.
  func shortEntry(_ e: Entry) -> [UInt8] {
    var s = [UInt8](repeating: 0, count: 32)
    for i in 0..<11 { s[i] = e.short[i] }
    s[11] = e.attributes
    s[12] = e.caseFlags
    s[13] = e.created.tenths
    put16(&s, 14, e.created.time)
    put16(&s, 16, e.created.date)
    put16(&s, 18, e.accessed)
    put16(&s, 20, UInt16(truncatingIfNeeded: e.firstCluster >> 16))
    put16(&s, 22, e.modified.time)
    put16(&s, 24, e.modified.date)
    put16(&s, 26, UInt16(truncatingIfNeeded: e.firstCluster))
    put32(&s, 28, e.isDirectory ? 0 : e.size)
    return s
  }

  /// The long-name entries for `units`, last first, each tied to `short`.
  func longEntries(_ units: [UInt16], short: [UInt8]) -> [UInt8] {
    let n = (units.count + 12) / 13
    let sum = Names.checksum(short)
    var out: [UInt8] = []
    for k in stride(from: n - 1, through: 0, by: -1) {
      var s = [UInt8](repeating: 0, count: 32)
      s[0] = UInt8(k + 1) | (k == n - 1 ? 0x40 : 0)
      s[11] = 0x0F
      s[13] = sum
      var j = 0
      for p in [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30] {
        let at = k * 13 + j
        let u: UInt16 = at < units.count ? units[at] : at == units.count ? 0 : 0xFFFF
        put16(&s, p, u)
        j += 1
      }
      out += s
    }
    return out
  }

  /// Entries `from` ..< `from + bytes.count / 32` of a directory whose
  /// chain is `clusters`, written.
  mutating func writeSlots(_ clusters: [UInt32], _ from: Int, _ bytes: [UInt8]) throws(FatError) {
    var done = 0
    while done < bytes.count {
      let at = from * 32 + done
      let index = at / clusterBytes, within = at % clusterBytes
      guard index < clusters.count else { throw .corrupt }
      let n = min(bytes.count - done, clusterBytes - within)
      try write(clusterOffset(clusters[index]) + UInt64(within), Array(bytes[done..<(done + n)]))
      done += n
    }
  }

  /// `count` entries from `from` of a directory whose chain is `clusters`.
  mutating func readSlots(_ clusters: [UInt32], _ from: Int, _ count: Int) throws(FatError) -> [UInt8] {
    var out: [UInt8] = []
    while out.count < count * 32 {
      let at = from * 32 + out.count
      let index = at / clusterBytes, within = at % clusterBytes
      guard index < clusters.count else { throw .corrupt }
      let n = min(count * 32 - out.count, clusterBytes - within)
      out += try read(clusterOffset(clusters[index]) + UInt64(within), n)
    }
    return out
  }

  /// The directory's own entries a short entry of `e` is written over.
  mutating func writeShort(_ e: Entry) throws(FatError) {
    guard e.slot >= 0 else { return }
    var h = ChainHint()
    let index = e.slot * 32 / clusterBytes
    let cluster = try locate(e.dir, index, &h)
    try write(clusterOffset(cluster) + UInt64(e.slot * 32 % clusterBytes), shortEntry(e))
  }
}
