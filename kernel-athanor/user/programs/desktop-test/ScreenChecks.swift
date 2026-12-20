// [BM] What the shell apps put on the screen, read from the composed frame (Radharc's `pixel`, the copy the output shows): a window is raised, its
// area sampled until two samples in a row are the same (a frame that is complete, never one half drawn), and the sample judged by what it holds.
import IPC
import Node
import Radharc
import Sys

/// What a grid of composed pixels holds: its most common colour (the window's ground), how many differ from it, and how many colours there are.
struct Look {
  var ground: UInt32 = 0
  var ink = 0
  var colours = 0
  var samples = 0
}

func look(_ pixels: [UInt32]) -> Look {
  var seen: [UInt32] = []
  var counts: [Int] = []
  for p in pixels {
    if let i = seen.firstIndex(of: p) { counts[i] += 1 } else { seen.append(p); counts.append(1) }
  }
  var best = 0
  for i in 0..<counts.count where counts[i] > counts[best] { best = i }
  return Look(ground: seen.isEmpty ? 0 : seen[best], ink: pixels.count - (counts.isEmpty ? 0 : counts[best]), colours: seen.count, samples: pixels.count)
}

/// `cols` by `rows` composed pixels spread over `area` (nil if one can't be read).
func sampleGrid(_ ns: Namespace, _ area: RadharcIPC.Area, cols: Int, rows: Int) -> [UInt32]? {
  var out: [UInt32] = []
  for r in 0..<rows {
    for c in 0..<cols {
      let x = Int(area.x) + (Int(area.width) - 1) * c / max(cols - 1, 1)
      let y = Int(area.y) + (Int(area.height) - 1) * r / max(rows - 1, 1)
      guard let p = composedPixel(ns, x, y) else { return nil }
      out.append(p)
    }
  }
  return out
}

/// The grid over `area` once two samples in a row are the same: the window's frame as it was completed.
func settledGrid(_ ns: Namespace, _ area: RadharcIPC.Area, cols: Int = 16, rows: Int = 10) -> [UInt32]? {
  var last = sampleGrid(ns, area, cols: cols, rows: rows)
  var result: [UInt32]? = nil
  _ = until {
    guard let now = sampleGrid(ns, area, cols: cols, rows: rows) else { return false }
    if let l = last, l == now { result = now; return true }
    last = now
    return false
  }
  return result
}

/// The entry titled `title`, from the windows list.
func entry(_ windows: inout RadharcIPC.WindowsClient, _ title: String) -> RadharcIPC.WindowEntry? {
  for e in ((try? windows.entries()) ?? []) where e.title.utf8.elementsEqual(title.utf8) { return e }
  return nil
}

/// Each app's window, raised, read from the composed frame once it has settled, and judged by what it holds; and the panel.
func screenChecks(_ ns: Namespace, _ windows: inout RadharcIPC.WindowsClient, titles: [String]) {
  var looks: [(title: String, look: Look, grid: [UInt32])] = []
  for t in titles {
    guard let e = entry(&windows, t) else { continue }
    try? windows.top(id: e.id)
    let raised = until { entry(&windows, t)?.focused == true || e.panel }
    appsCheck(raised, "\(t): raised to the top")
    guard let now = entry(&windows, t), let grid = settledGrid(ns, now.area) else {
      appsCheck(false, "\(t): its pixels settle to one frame")
      continue
    }
    appsCheck(true, "\(t): its pixels settle to one frame")
    let l = look(grid)
    looks.append((t, l, grid))
    // A window that drew has more than its ground: text and controls are ink on it, in more than two colours.
    appsCheck(l.ink >= 2, "\(t): has content over its ground (\(l.ink) of \(l.samples) samples differ)")
    appsCheck(l.colours >= 2, "\(t): draws more than its ground (\(l.colours))")
    appsCheck(l.ground != 0, "\(t): its ground isn't the black of an undrawn frame")
  }
  // Windows that show different things don't look the same: a frame read from the wrong window, or one never drawn, would.
  var distinct = true
  for i in 0..<looks.count {
    for j in (i + 1)..<max(looks.count, i + 1) where looks[i].grid == looks[j].grid {
      distinct = false
      Log.write("athanor: apps-test: \(looks[i].title) and \(looks[j].title) read the same\n")
    }
  }
  appsCheck(distinct, "no two windows read the same pixels")
  // The panel: the Deskbar's strip at the screen's top, over the desk, with its menu name and clock in it.
  if let bar = entry(&windows, "Deskbar") {
    appsCheck(bar.panel, "Deskbar: is a panel")
    appsCheck(bar.area.y == 0, "Deskbar: its panel is at the top of the screen")
  }
}
