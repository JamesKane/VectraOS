// SPDX-License-Identifier: BSD-3-Clause

// File names: UTF-8 (the system's) to and from UTF-16 (the long-name
// entries'), the 8.3 short names and the one made for a long name, and the
// checksum that ties them. Case rules: a name matches another when the
// bytes are the same but for ASCII case; a name made only of one case in
// its base and in its extension needs no long entry (the two NT case
// bits say which); any other gets a long entry and an 8.3 alias.

enum Names {
  /// UTF-16 of UTF-8 `bytes`; nil when they aren't well-formed.
  static func utf16(_ bytes: [UInt8]) -> [UInt16]? {
    var out: [UInt16] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
      let b = bytes[i]
      var scalar: UInt32
      var extra: Int
      switch b {
      case 0..<0x80: scalar = UInt32(b); extra = 0
      case 0xC2..<0xE0: scalar = UInt32(b & 0x1F); extra = 1
      case 0xE0..<0xF0: scalar = UInt32(b & 0x0F); extra = 2
      case 0xF0..<0xF5: scalar = UInt32(b & 0x07); extra = 3
      default: return nil
      }
      var k = 1
      while k <= extra {
        guard i + k < bytes.count, bytes[i + k] & 0xC0 == 0x80 else { return nil }
        scalar = scalar << 6 | UInt32(bytes[i + k] & 0x3F)
        k += 1
      }
      let least: UInt32 = extra == 0 ? 0 : extra == 1 ? 0x80 : extra == 2 ? 0x800 : 0x10000
      guard scalar >= least, scalar <= 0x10FFFF, !(scalar >= 0xD800 && scalar < 0xE000) else { return nil }
      if scalar >= 0x10000 {
        let v = scalar - 0x10000
        out.append(UInt16(0xD800 + (v >> 10)))
        out.append(UInt16(0xDC00 + (v & 0x3FF)))
      } else {
        out.append(UInt16(scalar))
      }
      i += extra + 1
    }
    return out
  }

  /// UTF-8 of UTF-16 `units`; an unpaired surrogate becomes U+FFFD.
  static func utf8(_ units: [UInt16]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(units.count * 3)
    var i = 0
    while i < units.count {
      var scalar = UInt32(units[i])
      i += 1
      if scalar >= 0xD800 && scalar < 0xDC00, i < units.count, units[i] >= 0xDC00, units[i] < 0xE000 {
        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (UInt32(units[i]) - 0xDC00)
        i += 1
      } else if scalar >= 0xD800 && scalar < 0xE000 {
        scalar = 0xFFFD
      }
      if scalar < 0x80 {
        out.append(UInt8(scalar))
      } else if scalar < 0x800 {
        out.append(UInt8(0xC0 | scalar >> 6))
        out.append(UInt8(0x80 | scalar & 0x3F))
      } else if scalar < 0x10000 {
        out.append(UInt8(0xE0 | scalar >> 12))
        out.append(UInt8(0x80 | (scalar >> 6) & 0x3F))
        out.append(UInt8(0x80 | scalar & 0x3F))
      } else {
        out.append(UInt8(0xF0 | scalar >> 18))
        out.append(UInt8(0x80 | (scalar >> 12) & 0x3F))
        out.append(UInt8(0x80 | (scalar >> 6) & 0x3F))
        out.append(UInt8(0x80 | scalar & 0x3F))
      }
    }
    return out
  }

  static func upper(_ b: UInt8) -> UInt8 { b >= 0x61 && b <= 0x7A ? b - 0x20 : b }
  static func lower(_ b: UInt8) -> UInt8 { b >= 0x41 && b <= 0x5A ? b + 0x20 : b }

  /// Whether two names are the same but for ASCII case.
  static func same(_ a: [UInt8], _ b: [UInt8]) -> Bool {
    guard a.count == b.count else { return false }
    for i in 0..<a.count where upper(a[i]) != upper(b[i]) { return false }
    return true
  }

  /// The checksum of an 11-byte short name that each long-name entry carries.
  static func checksum(_ short: [UInt8]) -> UInt8 {
    var sum: UInt8 = 0
    for i in 0..<11 { sum = ((sum & 1) << 7) &+ (sum >> 1) &+ short[i] }
    return sum
  }

  /// A long name's units, if FAT can hold it: 1 to 255 units, none of
  /// `" * / : < > ? \ |` or a control character, and not ending in a space
  /// or a period; nil otherwise.
  static func longName(_ name: [UInt8]) -> [UInt16]? {
    guard let units = utf16(name), !units.isEmpty, units.count <= 255 else { return nil }
    for u in units {
      if u < 0x20 { return nil }
      switch u {
      case 0x22, 0x2A, 0x2F, 0x3A, 0x3C, 0x3E, 0x3F, 0x5C, 0x7C: return nil
      default: break
      }
    }
    if units.last == 0x20 || units.last == 0x2E { return nil }
    if units.count == 1 && units[0] == 0x2E { return nil }
    if units.count == 2 && units[0] == 0x2E && units[1] == 0x2E { return nil }
    return units
  }

  /// A character an 8.3 name may hold, besides letters and digits.
  static func shortSpecial(_ u: UInt16) -> Bool {
    switch u {
    case 0x21, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2D, 0x40, 0x5E, 0x5F, 0x60, 0x7B, 0x7D, 0x7E: return true
    default: return false
    }
  }

  static func isLetter(_ u: UInt16) -> Bool { (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) }
  static func isDigit(_ u: UInt16) -> Bool { u >= 0x30 && u <= 0x39 }

  static func shortChar(_ u: UInt16) -> Bool { isLetter(u) || isDigit(u) || shortSpecial(u) }

  /// How a name is stored: the 11-byte short name, the NT case bits, and
  /// whether it needs long-name entries.
  struct Stored {
    var short: [UInt8]
    var flags: UInt8
    var long: Bool
  }

  /// The short name that holds `units` exactly (as 8.3 with the case bits),
  /// or nil if it needs a long entry.
  static func exactShort(_ units: [UInt16]) -> Stored? {
    var dot: Int? = nil
    for i in 0..<units.count where units[i] == 0x2E { dot = i }
    let base = dot.map { Array(units[..<$0]) } ?? units
    let ext = dot.map { Array(units[($0 + 1)...]) } ?? []
    guard !base.isEmpty, base.count <= 8, ext.count <= 3 else { return nil }
    var flags: UInt8 = 0
    for (part, bit) in [(base, UInt8(0x08)), (ext, UInt8(0x10))] {
      var lowers = false, uppers = false
      for u in part {
        guard shortChar(u) else { return nil }
        if u >= 0x61 && u <= 0x7A { lowers = true }
        if u >= 0x41 && u <= 0x5A { uppers = true }
      }
      if lowers && uppers { return nil }
      if lowers { flags |= bit }
    }
    var short = [UInt8](repeating: 0x20, count: 11)
    for i in 0..<base.count { short[i] = upper(UInt8(base[i])) }
    for i in 0..<ext.count { short[8 + i] = upper(UInt8(ext[i])) }
    return Stored(short: short, flags: flags, long: false)
  }

  /// The 8.3 alias of a long name `units`: its base and extension upper
  /// cased and cleaned; when anything was lost or cut, or `taken` says the
  /// plain alias is in use, a `~N` tail with the first N that is free.
  static func alias(_ units: [UInt16], taken: ([UInt8]) -> Bool) -> [UInt8] {
    var lossy = false
    var start = 0
    while start < units.count, units[start] == 0x2E {
      start += 1
      lossy = true
    }
    var dot: Int? = nil
    for i in start..<units.count where units[i] == 0x2E { dot = i }
    let baseUnits = dot.map { Array(units[start..<$0]) } ?? Array(units[start...])
    let extUnits = dot.map { Array(units[($0 + 1)...]) } ?? []
    func clean(_ part: [UInt16], _ limit: Int, _ lossy: inout Bool) -> [UInt8] {
      var out: [UInt8] = []
      for u in part {
        if u == 0x20 || u == 0x2E {
          lossy = true
          continue
        }
        if u < 0x80, shortChar(u) {
          out.append(upper(UInt8(u)))
        } else {
          out.append(0x5F)
          lossy = true
        }
      }
      if out.count > limit {
        out.removeSubrange(limit...)
        lossy = true
      }
      return out
    }
    // The whole base is kept for now: a tail decides how much stays.
    var base = clean(baseUnits, 255, &lossy)
    let ext = clean(extUnits, 3, &lossy)
    if base.isEmpty {
      base = [0x5F]
      lossy = true
    }
    func make(_ b: [UInt8]) -> [UInt8] {
      var s = [UInt8](repeating: 0x20, count: 11)
      for i in 0..<min(8, b.count) { s[i] = b[i] }
      for i in 0..<ext.count { s[8 + i] = ext[i] }
      return s
    }
    if !lossy, base.count <= 8 {
      let plain = make(base)
      if !taken(plain) { return plain }
    }
    var n = 1
    while true {
      var tail: [UInt8] = [0x7E]
      var digits: [UInt8] = []
      var v = n
      while v > 0 {
        digits.insert(UInt8(0x30 + v % 10), at: 0)
        v /= 10
      }
      tail += digits
      let keep = min(base.count, 8 - tail.count)
      let candidate = make(Array(base[..<keep]) + tail)
      if !taken(candidate) { return candidate }
      n += 1
      if n > 999_999 { return candidate }
    }
  }

  /// The long name a short entry stands for (UTF-8): base and extension
  /// with the NT case bits applied, the code page's high half read as
  /// Latin-1.
  static func shortName(_ short: [UInt8], flags: UInt8) -> [UInt8] {
    var units: [UInt16] = []
    var first = short[0]
    if first == 0x05 { first = 0xE5 }
    func part(_ range: Range<Int>, lower: Bool) -> [UInt16] {
      var end = range.upperBound
      while end > range.lowerBound, short[end - 1] == 0x20 { end -= 1 }
      var out: [UInt16] = []
      for i in range.lowerBound..<end {
        var b = i == 0 ? first : short[i]
        if lower { b = Names.lower(b) }
        out.append(UInt16(b))
      }
      return out
    }
    units = part(0..<8, lower: flags & 0x08 != 0)
    let ext = part(8..<11, lower: flags & 0x10 != 0)
    if !ext.isEmpty {
      units.append(0x2E)
      units += ext
    }
    return utf8(units)
  }
}
