// SPDX-License-Identifier: BSD-3-Clause

// A theme package's faces are files nobody has looked over, read by every
// program that draws text and by the compositor. Faces with bytes changed,
// tables cut and offsets moved go the whole way a face goes (read, shaped,
// drawn as coverage and as a field): each is refused, or drawn somehow, and
// none ends the program or takes it more than its share of work. The
// changes are the same on each run; DAMAGED_FONTS=N makes N to a face.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import GlyphAtlas
import OpenType
import Shape
import Testing

private func face(_ name: String) throws -> [UInt8] {
  var dir = #filePath
  for _ in 0..<4 { dir = String(dir[..<dir.lastIndex(of: "/")!]) }
  return [UInt8](try Data(contentsOf: URL(filePath: "\(dir)/data/fonts/\(name)")))
}

/// SplitMix64: the same numbers from the same seed.
private struct Numbers: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
    return z ^ z >> 31
  }
}

/// What a program does with a face. Whether it could be read at all.
private func use(_ bytes: [UInt8]) -> Bool {
  guard let font = try? Font(bytes) else { return false }
  _ = font.isUsable
  _ = font.styleName
  let shaper = Shaper(font)
  var cache = GlyphCache(coverageSize: 256, fieldSize: 128)
  let text = "AV\u{E9}ffi fl 1/2 e\u{301}\u{AD}".unicodeScalars.map { $0.value }
  for g in shaper.shape(text) + [ShapedGlyph(glyph: 0, cluster: 0, xAdvance: 0, yAdvance: 0, xOffset: 0, yOffset: 0)] {
    _ = try? font.horizontalMetrics(g.glyph)
    _ = try? font.extents(g.glyph)
    _ = cache.coverage(font, fontID: 1, glyph: g.glyph, pixelsPerEm: 15, quarter: 1)
    if g.cluster < 2 { _ = cache.field(font, fontID: 1, glyph: g.glyph) }
  }
  return true
}

/// The tables whose bytes say where others are, or how many: where damage
/// goes furthest.
private let telling = ["head", "hhea", "maxp", "OS/2", "post", "cmap", "name", "loca", "GSUB", "GPOS", "GDEF", "kern", "CFF "]

@Test(arguments: ["ibm-plex-sans/IBMPlexSans-Regular.ttf", "source-code-pro/SourceCodePro-Regular.otf", "noto-sans/NotoSans-Regular.ttf"])
func aDamagedFaceIsRefusedOrDrawn(_ name: String) throws {
  let whole = try face(name)
  #expect(use(whole))
  let rounds = ProcessInfo.processInfo.environment["DAMAGED_FONTS"].flatMap { Int($0) } ?? 150
  var tables: [(offset: Int, length: Int)] = []
  func u32(_ b: [UInt8], _ at: Int) -> Int { b[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
  for i in 0..<(Int(whole[4]) << 8 | Int(whole[5])) {
    let r = 12 + 16 * i
    if telling.contains(String(decoding: whole[r..<r + 4], as: UTF8.self)) { tables.append((u32(whole, r + 8), u32(whole, r + 12))) }
  }
  var numbers = Numbers(state: UInt64(whole.count))
  var read = 0
  for round in 0..<rounds {
    var b = whole
    for _ in 0..<Int.random(in: 1...6, using: &numbers) {
      // In a telling table near its start, most often; else anywhere.
      let at: Int
      if Int.random(in: 0..<8, using: &numbers) > 0, let t = tables.randomElement(using: &numbers), t.length > 2 {
        at = t.offset + Int.random(in: 0..<(Bool.random(using: &numbers) ? min(t.length, 200) : t.length) - 1, using: &numbers)
      } else {
        at = Int.random(in: 0..<b.count - 1, using: &numbers)
      }
      switch Int.random(in: 0..<4, using: &numbers) {
      case 0: b[at] = UInt8.random(in: 0...255, using: &numbers)
      case 1: b[at] = 0xFF; b[at + 1] = 0xFF
      case 2: b[at] = 0; b[at + 1] = 0
      default: b[at] ^= 1 << UInt8.random(in: 0..<8, using: &numbers)
      }
    }
    if round % 10 == 9 { b.removeLast(Int.random(in: 1..<b.count, using: &numbers)) }
    let start = ContinuousClock.now
    if use(b) { read += 1 }
    if rounds > 1000, ContinuousClock.now - start > .seconds(2) { print("damaged: \(name) round \(round) took \(ContinuousClock.now - start)") }
  }
  // Damage that is mostly refused at the door would say little of what is past it.
  #expect(read > rounds / 4, "\(read) of \(rounds) read")
}
