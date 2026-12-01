// SPDX-License-Identifier: BSD-3-Clause

// Icon files (IconFile.swift, iconsgen(1)): the committed ones in ui/icons/files are what iconsgen writes
// from the storyboard's sheet and ui/icons/apps.svg; a file reads back as the shape it came from; what is
// not an icon file, or is one that would hurt the rasterizer, is refused, with the line; and a loaded icon
// reaches the screen, each under its own atlas id.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import GlyphAtlas
import IconGen
import Raster
import Testing
import TextLayout
import UICore

private let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent()

private func text(_ path: String) throws -> String {
  try String(contentsOf: root.appending(path: path), encoding: .utf8)
}

private func read(_ s: String) throws(IconFileError) -> IconShape { try IconShape(file: Array(s.utf8)) }

@Test func theCommittedIconFilesAreWhatIconsgenWrites() throws {
  let sheets = try readIcons(storyboard: text("docs/design/shell-storyboard.html"))
    + readIcons(storyboard: text("ui/icons/apps.svg"))
  let files = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "ui/icons/files").path)
    .filter { $0.hasSuffix(".icon") }.sorted()
  #expect(files == ["folder.icon", "guide.icon", "inspector.icon", "preferences.icon", "terminal.icon"])
  for file in files {
    let name = String(file.dropLast(".icon".count))
    let icon = try #require(sheets.first { $0.name == name }, "\(file) has no icon in a sheet")
    #expect(try text("ui/icons/files/\(file)") == iconFile(icon),
            "stale: run .build/debug/iconsgen --icon \(name) ui/icons/files/\(file) SHEET")
  }
}

@Test func anIconFileReadsBackAsTheSheetsIcon() throws {
  for name in ["folder", "terminal"] {
    let shape = try read(text("ui/icons/files/\(name).icon"))
    let sheet = try #require(IconData.index(name).map { IconData.all[$0] })
    #expect(shape.elements.count == sheet.elements.count)
    for (a, b) in zip(shape.elements, sheet.elements) {
      #expect(a.fill == b.fill && a.fillTo == b.fillTo && a.stroke == b.stroke && a.path.count == b.path.count)
      for (x, y) in zip(a.path, b.path) { #expect(abs(x - y) < 0.0001, "\(name): \(x) is not \(y)") }
    }
  }
  // The apps' own are new icons, each different.
  let own = try ["inspector", "guide", "preferences"].map { try read(text("ui/icons/files/\($0).icon")) }
  #expect(own[0] != own[1] && own[1] != own[2] && own.allSatisfy { !$0.elements.isEmpty })
}

@Test func whatIsNotAnIconFileIsRefused() {
  let good = "icon 1\ne edge 40 edge 40 edge 100 0 1 1 1 9 1 1 9 9 3\n"
  #expect((try? read(good)) != nil)
  // Not one: another version, no header, nothing in it, binary.
  for bad in ["", "icon 2\ne edge 40 edge 40 edge 100 0 1 1 3\n", "e edge 40 edge 40 edge 100 0 1 1 3\n", "icon 1\n",
              "icon 1\n\n \n", "\u{7F}ELF\u{1}\u{1}"] {
    #expect(throws: IconFileError.notAnIconFile) { _ = try read(bad) }
  }
  // A line it can't use says which: a paint, a percent, an op, a missing coordinate, a path that doesn't start
  // with a move, a number out of the view box's reach or not a number.
  let lines = [
    "e edge 40 edge 40 gold 100 0 1 1 3",
    "e edge 140 edge 40 edge 100 0 1 1 3",
    "e edge 40.5 edge 40 edge 100 0 1 1 3",
    "e edge 40 edge 40 edge 100 0 1 1 7 2 2",
    "e edge 40 edge 40 edge 100 0 1 1 1 2",
    "e edge 40 edge 40 edge 100 2 1 1 1 1 1 1",
    "e edge 40 edge 40 edge 100 1 1 1 3",
    "e edge 40 edge 40 edge 100 0 1 1 1 500 2",
    "e edge 40 edge 40 edge 100 0 1 1 1 -65 2",
    "e edge 40 edge 40 edge 100 0 1 1 1 1e9 2",
    "e edge 40 edge 40 edge 100 0 1 1 1 nan 2",
    "e edge 40 edge 40 edge 100 0 1 1 1 . 2",
    "e edge 40 edge 40 edge 100 0 1 1 1 1234567890 2",
    "e edge 40 edge 40 edge 100",
    "path 0 1 1",
    "# nothing",
  ]
  for line in lines {
    #expect(throws: IconFileError.bad(line: 3), "\(line)") { _ = try read("icon 1\n" + good.dropFirst(7) + line + "\n") }
  }
  // Its size: too many elements, too many numbers, too many bytes.
  let element = "e edge 40 edge 40 edge 100 0 1 1 3\n"
  #expect(throws: IconFileError.tooBig) {
    _ = try read("icon 1\n" + String(repeating: element, count: IconShape.fileLimit.elements + 1))
  }
  let long = "e edge 40 edge 40 edge 100 0 1 1" + String(repeating: " 1 2 2", count: 200) + "\n"
  #expect(throws: IconFileError.tooBig) { _ = try read("icon 1\n" + String(repeating: long, count: 8)) }
  #expect(throws: IconFileError.tooBig) {
    _ = try IconShape(file: Array(good.utf8) + [UInt8](repeating: 10, count: IconShape.fileLimit.bytes))
  }
}

@Test func aLoadedIconReachesTheScreenUnderItsOwnID() throws {
  let shape = try read(text("ui/icons/files/inspector.icon"))
  var p = Painter(theme: .neonTab, fonts: try storyboardFonts(), scale: 1, cache: GlyphCache(coverageSize: 256, fieldSize: 64))
  let one = IconRef("inspector", shape: shape, id: 100, color: 0x00E5FF, emblem: 0xFF8800)
  p.icon(one, 10, 10, size: 32)
  var other = shape
  other.elements.removeLast()
  p.icon(IconRef("inspector", shape: other, id: 101, color: 0x00E5FF, emblem: 0xFF8800), 60, 10, size: 32)
  // The sheet's, by name, beside them.
  p.icon(IconRef("cube", color: 0x00E5FF), 110, 10, size: 32)
  let quads = p.list.quads.filter { $0.kind == UIQuad.image }
  #expect(quads.count == 3)
  // Each a different rendering in the atlas, and one drawn again is the same place.
  #expect(Set(quads.map { [$0.atlasX, $0.atlasY] }).count == 3)
  p.icon(one, 10, 60, size: 32)
  let again = p.list.quads.filter { $0.kind == UIQuad.image }.last
  #expect(again?.atlasX == quads[0].atlasX && again?.atlasY == quads[0].atlasY)
  var canvas = Canvas(width: 160, height: 100, color: 0x0A0A12)
  p.render(into: &canvas)
  // The emblem is drawn in its colour.
  #expect(canvas.pixels.contains(0xFF8800) || canvas.pixels.contains { $0 >> 16 > 0xE0 && $0 >> 8 & 0xFF > 0x60 })
  #expect(canvas.pixels[20 * 160 + 20] != 0x0A0A12 || canvas.pixels.filter { $0 != 0x0A0A12 }.count > 100)
}
