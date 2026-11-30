// SPDX-License-Identifier: BSD-3-Clause

// Icon files: an icon of the sheet's kind (`IconShape`: elements in paint order, each a path in the
// 32-unit view box with its fill, its fill's far end and its stroke) as a file a program reads, so an app
// brings its own (manifest(6)'s `icon`). iconsgen(1) writes them from the same SVG it reads the sheet
// from. The text is a line `icon 1`, then a line for each element:
//
//     e FILL PCT FILL-TO PCT STROKE PCT OP ...
//
// each paint a role (`none`, `edge`, `emblem` or `background`) and the percent of it mixed over the
// background, then the path as the table has it: `0 x y` moves, `1 x y` draws a line, `2 x1 y1 x2 y2 x y`
// a cubic, `3` closes. The first op moves. A file is read from a volume an app wrote, so it is checked:
// its size, the ops, and every coordinate within a few view boxes of the icon's.
//
// The reader is bytes and arithmetic, with no String, Foundation or libm, as tier 0 has none.

public enum IconFileError: Error, Equatable, Sendable {
  case notAnIconFile
  /// A line the reader refused, counting from 1.
  case bad(line: Int)
  case tooBig
}

extension IconShape {
  /// The most an icon file may hold: its bytes, its elements and its path numbers.
  public static let fileLimit = (bytes: 64 * 1024, elements: 64, numbers: 4096)

  /// The icon a file holds. Its `name` is empty: the file's name is the caller's.
  public init(file bytes: [UInt8]) throws(IconFileError) {
    guard bytes.count <= Self.fileLimit.bytes else { throw .tooBig }
    var lines: [ArraySlice<UInt8>] = []
    var start = 0
    for (i, b) in bytes.enumerated() where b == 10 {
      lines.append(bytes[start..<i])
      start = i + 1
    }
    if start < bytes.count { lines.append(bytes[start...]) }
    guard let head = lines.first else { throw .notAnIconFile }
    let h = IconShape.words(head)
    guard h.count == 2, IconShape.isWord(h[0], "icon"), IconShape.isWord(h[1], "1") else { throw .notAnIconFile }
    var out: [IconElement] = []
    var total = 0
    for (n, line) in lines.enumerated().dropFirst() {
      let w = IconShape.words(line)
      if w.isEmpty { continue }
      let at = n + 1
      guard IconShape.isWord(w[0], "e"), w.count >= 8 else { throw .bad(line: at) }
      guard let fill = IconShape.paint(w[1], w[2]), let to = IconShape.paint(w[3], w[4]),
        let stroke = IconShape.paint(w[5], w[6])
      else { throw .bad(line: at) }
      var path: [Float] = []
      var k = 7
      while k < w.count {
        guard let code = IconShape.number(w[k]), code == 0 || code == 1 || code == 2 || code == 3 else {
          throw .bad(line: at)
        }
        let op = Int(code)
        let arity = op == 3 ? 0 : op == 2 ? 6 : 2
        guard k + arity < w.count, !path.isEmpty || op == 0 else { throw .bad(line: at) }
        path.append(code)
        var j = 1
        while j <= arity {
          guard let v = IconShape.number(w[k + j]), v >= -64, v <= 96 else { throw .bad(line: at) }
          path.append(v)
          j += 1
        }
        k += arity + 1
      }
      total += path.count
      guard total <= Self.fileLimit.numbers, out.count < Self.fileLimit.elements else { throw .tooBig }
      out.append(IconElement(fill: fill, fillTo: to, stroke: stroke, path: path))
    }
    guard !out.isEmpty else { throw .notAnIconFile }
    self.init(name: "", elements: out)
  }

  /// The words of a line, split at spaces, tabs and a CR.
  static func words(_ line: ArraySlice<UInt8>) -> [ArraySlice<UInt8>] {
    var out: [ArraySlice<UInt8>] = []
    var i = line.startIndex
    while i < line.endIndex {
      while i < line.endIndex, line[i] == 32 || line[i] == 9 || line[i] == 13 { i += 1 }
      var j = i
      while j < line.endIndex, line[j] != 32, line[j] != 9, line[j] != 13 { j += 1 }
      if j > i { out.append(line[i..<j]) }
      i = j
    }
    return out
  }

  static func isWord(_ w: ArraySlice<UInt8>, _ s: StaticString) -> Bool {
    unsafe w.elementsEqual(UnsafeBufferPointer(start: s.utf8Start, count: s.utf8CodeUnitCount))
  }

  static func paint(_ role: ArraySlice<UInt8>, _ percent: ArraySlice<UInt8>) -> IconPaint? {
    let r: IconRole
    if isWord(role, "none") {
      r = .none
    } else if isWord(role, "edge") {
      r = .edge
    } else if isWord(role, "emblem") {
      r = .emblem
    } else if isWord(role, "background") {
      r = .background
    } else {
      return nil
    }
    guard let p = number(percent), p >= 0, p <= 100, p == Float(Int(p)) else { return nil }
    return IconPaint(r, Int(p))
  }

  /// A decimal number: a sign, digits and a fraction, of at most 9 digits. Not an exponent, an empty
  /// number or a lone sign.
  static func number(_ w: ArraySlice<UInt8>) -> Float? {
    var i = w.startIndex
    var negative = false
    if i < w.endIndex, w[i] == 45 || w[i] == 43 {
      negative = w[i] == 45
      i += 1
    }
    var mantissa = 0, divisor = 1, digits = 0
    var fraction = false
    while i < w.endIndex {
      let c = w[i]
      if c == 46, !fraction {
        fraction = true
      } else if c >= 48, c <= 57 {
        digits += 1
        guard digits <= 9 else { return nil }
        mantissa = mantissa * 10 + Int(c - 48)
        if fraction { divisor *= 10 }
      } else {
        return nil
      }
      i += 1
    }
    guard digits > 0 else { return nil }
    let v = Float(Double(mantissa) / Double(divisor))
    return negative ? -v : v
  }
}
