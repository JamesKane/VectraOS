// [BM] What the shell apps put on the screen, read from the composed frame (Radharc's `pixel`, the copy the output shows): a window is raised, its
// area read from one complete frame (every sample of a read comes from the frame Radharc numbers in it, never from two), taken once the frame
// count has passed the moment the change was seen, and judged by what it holds.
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

/// `cols` by `rows` samples spread over an area, all from one frame: its number, whether a change or a present was waiting to be shown
/// then (`pending`), and the samples, a row after another.
struct FrameSample {
  var frame = 0
  var pending = false
  /// The frame from which the area read has been as it is (`since` in Radharc's answer): the samples are every frame's from it to `frame`.
  var since = 0
  var pixels: [UInt32] = []
}

/// The frames Radharc has composed, from its status (`frames N`).
func framesNow(_ ns: Namespace) -> Int { statusNumbers(ns, "frames").first ?? 0 }

/// One read of `pixel`'s area: at most 4096 samples, all from the frame shown at that read (nil if it can't be read).
func readSample(_ ns: Namespace, x: Int, y: Int, width: Int, height: Int, cols: Int, rows: Int) -> FrameSample? {
  guard var f = try? ns.open("/svc/windows/pixel"), (try? f.writeText("\(x) \(y) \(width) \(height) \(cols) \(rows)")) != nil,
    let text = try? f.readText()
  else { return nil }
  let lines = Array(text.utf8).split(separator: 0x0A)
  guard let head = lines.first, head.starts(with: Array("frame ".utf8)) else { return nil }
  // `frame <n> settled|pending since <n>`
  let words = head.split(separator: 0x20)
  guard words.count == 5 else { return nil }
  func number(_ w: ArraySlice<UInt8>) -> Int { w.reduce(0) { $0 * 10 + Int($1) - 0x30 } }
  var out = FrameSample()
  out.frame = number(words[1])
  out.pending = words[2].first == UInt8(ascii: "p")
  out.since = number(words[4])
  for line in lines.dropFirst() {
    var v: UInt32 = 0, digits = 0
    for b in line {
      v = v << 4 | UInt32(b >= 0x61 ? b - 0x61 + 10 : b - 0x30)
      digits += 1
      if digits == 6 { out.pixels.append(v); v = 0; digits = 0 }
    }
  }
  return out.pixels.count == cols * rows ? out : nil
}

/// The screen's size, from Radharc's status (`screen WxH`).
func screenSize(_ ns: Namespace) -> (width: Int, height: Int) {
  let line = Array((ns.readText("/svc/windows/status") ?? "").utf8).split(separator: 0x0A).first { $0.starts(with: Array("screen ".utf8)) } ?? []
  let parts = line.dropFirst(7).split(separator: UInt8(ascii: "x"))
  guard parts.count == 2 else { return (0, 0) }
  func n(_ s: ArraySlice<UInt8>) -> Int { s.reduce(0) { $0 * 10 + Int($1) - 0x30 } }
  return (n(parts[0]), n(parts[1]))
}

/// `cols` by `rows` samples over `area` (kept on the screen) from one complete frame that shows everything that happened before the
/// frame count read `after`: a frame numbered past it, or that one with nothing left to show. Read in as many reads as it takes, all
/// from the same frame; nil if none came within the wait.
func frameGrid(_ ns: Namespace, _ area: RadharcIPC.Area, cols: Int = 16, rows: Int = 10, after: Int) -> [UInt32]? {
  frameRead(ns, area, cols: cols, rows: rows, after: after, strictly: false)?.pixels
}

/// As `frameGrid`, with the frame's number; `strictly`, only a frame numbered past `after` (the next one after a frame judged).
func frameRead(_ ns: Namespace, _ area: RadharcIPC.Area, cols: Int, rows: Int, after: Int, strictly: Bool) -> FrameSample? {
  let screen = screenSize(ns)
  let x0 = max(0, Int(area.x)), y0 = max(0, Int(area.y))
  let x1 = min(screen.width, Int(area.x) + Int(area.width)), y1 = min(screen.height, Int(area.y) + Int(area.height))
  guard x1 > x0, y1 > y0 else { return nil }
  let cols = min(cols, x1 - x0), rows = min(rows, y1 - y0)
  let band = max(1, 4096 / cols)
  var result: FrameSample? = nil
  _ = untilSlow {
    var pixels: [UInt32] = []
    var frame = -1, since = 0
    var r = 0
    while r < rows {
      let n = min(band, rows - r)
      // The rows r..<r+n of the grid, as the whole grid places them.
      let top = y0 + (y1 - y0 - 1) * r / max(rows - 1, 1)
      let bottom = y0 + (y1 - y0 - 1) * (r + n - 1) / max(rows - 1, 1)
      guard let s = readSample(ns, x: x0, y: top, width: x1 - x0, height: n == 1 ? 1 : bottom - top + 1, cols: cols, rows: n) else { return false }
      if r == 0 && !(s.frame > after || (!strictly && s.frame == after && !s.pending)) { return false }
      if r == 0 { frame = s.frame }
      since = max(since, s.since)
      pixels += s.pixels
      r += n
    }
    // Each band is what every frame from its `since` to the one it was read at showed there, and the first band's frame is the
    // earliest read: when no band changed after it, all of them are that frame's. A band that changed between the reads: all again.
    guard since <= frame else { return false }
    result = FrameSample(frame: frame, pending: false, since: since, pixels: pixels)
    return true
  }
  return result
}

/// The first complete frame, from the one after `after` on, whose samples over `area` have content (ink over a ground that isn't black,
/// in more than one colour): a window or popup listed before its client's first present shows none until that present. Each frame is
/// judged whole and the next one waited for; the last frame read if none had it within the wait.
func contentGrid(_ ns: Namespace, _ area: RadharcIPC.Area, cols: Int = 16, rows: Int = 10, after: Int) -> [UInt32]? {
  frameUntil(ns, area, cols: cols, rows: rows, after: after) { pixels in
    let l = look(pixels)
    return l.ink >= 2 && l.colours >= 2 && l.ground != 0
  }
}

/// The first complete frame, from the one after `after` on (or `after` itself once settled, unless `strictly`), whose samples over
/// `area` satisfy `judge`: each frame is judged whole and the next one waited for. The last frame read if none did within the wait;
/// nil if none was read. A change that came before the wait began is in a frame numbered past `after`, so it isn't missed.
func frameUntil(_ ns: Namespace, _ area: RadharcIPC.Area, cols: Int, rows: Int, after: Int, strictly: Bool = false,
                _ judge: ([UInt32]) -> Bool) -> [UInt32]? {
  var judged = after, strict = strictly
  var last: [UInt32]? = nil
  _ = untilSlow {
    guard let f = frameRead(ns, area, cols: cols, rows: rows, after: judged, strictly: strict) else { return false }
    judged = f.frame
    strict = true
    last = f.pixels
    return judge(f.pixels)
  }
  return last
}

/// The entry titled `title`, from the windows list.
func entry(_ windows: inout RadharcIPC.WindowsClient, _ title: String) -> RadharcIPC.WindowEntry? {
  for e in ((try? windows.entries()) ?? []) where e.title.utf8.elementsEqual(title.utf8) { return e }
  return nil
}

/// Each app's window, raised, read from the first complete frame that shows its content (an app may draw after its window is listed), and judged by what it holds; and the panel.
func screenChecks(_ ns: Namespace, _ windows: inout RadharcIPC.WindowsClient, titles: [String]) {
  var looks: [(title: String, look: Look, grid: [UInt32])] = []
  for t in titles {
    guard let e = entry(&windows, t) else { continue }
    try? windows.top(id: e.id)
    let raised = until { entry(&windows, t)?.focused == true || e.panel || e.desktop }
    appsCheck(raised, "\(t): raised to the top")
    let seen = framesNow(ns)
    guard let now = entry(&windows, t), let grid = contentGrid(ns, now.area, cols: 64, rows: 40, after: seen) else {
      appsCheck(false, "\(t): its pixels are read from one complete frame")
      continue
    }
    appsCheck(true, "\(t): its pixels are read from one complete frame")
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
