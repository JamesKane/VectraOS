// SPDX-License-Identifier: BSD-3-Clause

// Faces made to do harm, each written into a face that is sound: a number
// that is no integer where one is used as one, glyph numbers past the last,
// and glyphs made of glyphs made of glyphs. (Damage at random, which seldom
// makes one of these, is text/layout/tests/DamagedFontTests.swift.)

@testable import OpenType
import Testing

/// Face `path` with `program` written over the charstring of a glyph long
/// enough to hold it, ended there; the glyph.
private func charstring(_ program: [UInt8], in path: String) throws -> (Font, Int) {
  var bytes = try #require(readFile(path))
  let font = try Font(bytes)
  guard case .cff(let cff) = font.outlines else { throw FontError.notAFont }
  let glyph = try #require(cff.charStrings.items.firstIndex { $0.count >= program.count })
  let at = cff.charStrings.items[glyph].start
  bytes.replaceSubrange(at..<at + program.count, with: program)
  return (try Font(bytes), glyph)
}

/// 32000 squared `n` times over: past any integer, then past any number.
private func huge(_ n: Int) -> [UInt8] { 
  var out: [UInt8] = [28, 0x7D, 0x00]
  for _ in 0..<n { out += [12, 27, 12, 24] }
  return out
}

/// `huge(n)`, then the rest.
private let programs: [[UInt8]] = {
  let tails: [(Int, [UInt8])] = [
    (9, [10]),  // callsubr
    (9, [29]),  // callgsubr
    (9, [12, 29, 14]),  // index
    (9, [12, 21, 14]),  // get
    (9, [139, 12, 30, 14]),  // roll
    (5, [139, 21, 14]),  // rmoveto, out past everything
    (9, [139, 21, 14]),
  ]
  return tails.map { huge($0.0) + $0.1 }
}()

@Test(arguments: programs)
func aCharstringsNumbersAreChecked(_ program: [UInt8]) throws {
  let (font, glyph) = try charstring(program, in: testFonts[1])
  #expect(throws: FontError.self) { try font.outline(glyph) }
  #expect(throws: FontError.self) { try font.extents(glyph) }
}

@Test func aRealNumbersExponentIsBounded() {
  #expect(CFF.parseReal("1e99999999999999999999999") == .infinity)
  #expect(CFF.parseReal("1e-99999999999999999999999") == 0)
  #expect(CFF.parseReal("-2.5e2") == -250)
  #expect(throws: FontError.self) { try CFF.whole(.infinity) }
  #expect(throws: FontError.self) { try CFF.whole(.nan) }
}

@Test func aCharacterMapsGlyphNumbersDontOverflow() throws {
  // Format 12, one group: every code point from 0, from the last glyph number there is.
  let table: [UInt8] = [0, 0, 0, 1, 0, 3, 0, 10, 0, 0, 0, 12,
                        0, 12, 0, 0, 0, 0, 0, 28, 0, 0, 0, 0, 0, 0, 0, 1,
                        0, 0, 0, 0, 0, 0x10, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
  let map = try #require(try CharacterMap(Bytes(table)))
  #expect(map.glyph(for: 0x41) == 0xFFFF_FFFF + 0x41)
}

/// Twelve glyphs, each made of eight of the next: 8^11 of the last, from
/// under a kilobyte.
@Test func aGlyphOfTooManyPartsIsRefused() throws {
  var bytes = try #require(readFile(testFonts[0]))
  let font = try Font(bytes)
  guard case .glyf(let glyf) = font.outlines else { throw FontError.notAFont }
  let room = 10 + 8 * 6
  var chain: [Int] = []
  for g in 1..<font.glyphCount where chain.count < 11 { if try glyf.data(g).count >= room { chain.append(g) } }
  chain.append(font.glyph(for: 0x65))
  for (g, next) in zip(chain, chain.dropFirst()) {
    var made: [UInt8] = [0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0]
    for k in 0..<8 { made += [0, k < 7 ? 0x22 : 0x02, UInt8(next >> 8), UInt8(next & 0xFF), 0, 0] }
    let at = try glyf.data(g).start
    bytes.replaceSubrange(at..<at + room, with: made)
  }
  let bomb = try Font(bytes)
  #expect(throws: FontError.malformed("a glyph of too many parts")) { try bomb.outline(chain[0]) }
  // Its last three are 64 of a letter: more than any font's, and drawn.
  #expect(try !bomb.outline(chain[9]).contours.isEmpty)
}
