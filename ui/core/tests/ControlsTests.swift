// SPDX-License-Identifier: BSD-3-Clause

// Kit controls after the HIG audit: a table's scrollbar beside its data
// and its numeric headers over their numbers (KC2, KC3), and the choices,
// a check box, radio buttons and a group (KC4, KC5).

import AccessTree
import GlyphAtlas
import Testing
import TextLayout
import UICore

private func controlsUI(width: Float = 500, height: Float = 200) throws -> UI {
  UI(painter: Painter(theme: .neonTab, fonts: try storyboardFonts(), scale: 1,
                      cache: GlyphCache(coverageSize: 1024, fieldSize: 128)),
     width: width, height: height)
}

/// A table of 40 rows whose columns fill the box exactly, as the
/// Inspector's did, the last numeric.
private func tableFrame(_ u: inout UI, _ input: FrameInput = FrameInput()) {
  var edit = ""
  u.begin(input)
  let others: [Float] = [80, 60, 70]
  let widths = [u.width - others.reduce(0, +)] + others
  _ = u.table("t", count: 40, rowHeight: 20, columns: ["Name", "State", "Memory", "Process"], widths: widths,
              numeric: [false, false, true, true], editText: &edit) { r in
    TableRow(cells: ["name \(r)", "ok", "\(r) KiB", "\(1000 + r)"])
  }
  u.end()
}

@Test func aTablesBarLiesBesideItsLastColumn() throws {
  var u = try controlsUI()
  for _ in 0..<4 { tableFrame(&u) }
  let track = try #require(u.access.first { $0.label == "vertical scrollbar" })
  let cells = u.access.filter { $0.role == .cell }
  #expect(!cells.isEmpty)
  // No cell reaches under the bar, and no bar across to reach them by.
  #expect(cells.allSatisfy { $0.x + $0.width <= track.x + 0.5 })
  #expect(!u.access.contains { $0.label == "horizontal scrollbar" })
}

@Test func aNumericColumnsHeaderEndsWhereItsNumbersDo() throws {
  var u = try controlsUI()
  for _ in 0..<4 { tableFrame(&u) }
  let headers = u.access.filter { $0.role == .columnHeader }
  let cells = u.access.filter { $0.role == .cell }
  let last = try #require(headers.last)
  let column = cells.filter { $0.x == last.x }
  #expect(!column.isEmpty && column.allSatisfy { $0.width == last.width })
  // Its text's last glyph is at the cell's right edge, the numbers'.
  let band = u.painter.list.quads.filter { $0.isGlyph && $0.y < last.y + last.height }
  let right = band.map { $0.x + $0.width }.max() ?? 0
  #expect(right <= last.x + last.width + 0.5 && right > last.x + last.width - 14, "the header ends at \(right) in a column to \(last.x + last.width)")
}

@Test func radioButtonsInAGroupChooseOneAndACheckBoxFlips() throws {
  var u = try controlsUI(width: 300, height: 220)
  var chosen = 0
  var on = false
  func frame(_ input: FrameInput = FrameInput()) {
    u.begin(input)
    u.openGroup("theme", legend: "Theme")
    for (k, name) in ["Platinum Indigo", "Neon Tab"].enumerated() {
      if u.radio("r\(k)", name, isOn: chosen == k) { chosen = k }
    }
    u.close()
    if u.checkbox("contrast", "High contrast", isOn: on) { on.toggle() }
    u.end()
  }
  func click(_ label: String) throws {
    let node = try #require(u.access.first { $0.role == .toggle && $0.label == label })
    let (x, y) = (node.x + node.width / 2, node.y + node.height / 2)
    frame(FrameInput(pointerX: x, pointerY: y))
    frame(FrameInput(pointerX: x, pointerY: y, down: true, pressed: true))
    frame(FrameInput(pointerX: x, pointerY: y, released: true))
    frame(FrameInput())
  }
  frame()
  frame()
  func checked(_ label: String) -> Bool { u.access.first { $0.label == label }?.states.contains(.checked) ?? false }
  #expect(u.access.contains { $0.role == .group && $0.label == "Theme" })
  #expect(checked("Platinum Indigo") && !checked("Neon Tab") && !checked("High contrast"))
  try click("Neon Tab")
  #expect(chosen == 1 && checked("Neon Tab") && !checked("Platinum Indigo"))
  try click("High contrast")
  #expect(on && checked("High contrast"))
  try click("High contrast")
  #expect(!on)
  // The radios sit inside their group's frame.
  let group = try #require(u.access.first { $0.role == .group && $0.label == "Theme" })
  for label in ["Platinum Indigo", "Neon Tab"] {
    let r = try #require(u.access.first { $0.label == label })
    #expect(r.x >= group.x && r.x + r.width <= group.x + group.width && r.y >= group.y && r.y + r.height <= group.y + group.height)
  }
}
