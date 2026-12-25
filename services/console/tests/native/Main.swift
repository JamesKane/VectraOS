// SPDX-License-Identifier: BSD-3-Clause

// console-test (athanor-uefi-boot-console, -bootlog): where the system's
// log is drawn. With the argument `alone` the image has no Radharc, and the
// log is on the boot framebuffer, read back pixel by pixel. Without it,
// Radharc has taken the screen and the console draws in a window, takes the
// screen back when Radharc ends, and gives it up again to the next one; a
// console that starts again under Radharc gives the screen up too.

import Console
import IPC
import Node
import Sys

func holds(_ text: String, _ word: String) -> Bool {
  let t = Array(text.utf8), w = Array(word.utf8)
  guard !w.isEmpty, t.count >= w.count else { return false }
  for i in 0...(t.count - w.count) where t[i..<(i + w.count)].elementsEqual(w) { return true }
  return false
}

func status(_ ns: Namespace) -> String { ns.readText("/mnt/console/status") ?? "" }

/// How often `line` is in the log kept.
func count(_ ns: Namespace, _ line: String) -> Int {
  guard var f = try? ns.open("/mnt/console/kprint") else { return 0 }
  var text: [UInt8] = []
  // (A read at the end of what is kept waits, so it is read until the mark written below.)
  let mark = Array("console-test: mark \(Clock.monotonic())".utf8)
  Log.write(String(decoding: mark, as: UTF8.self) + "\n")
  while let bytes = try? f.read(offset: UInt64(text.count), max: 4096), !bytes.isEmpty {
    text += bytes
    let from = max(0, text.count - bytes.count - mark.count)
    var found = false
    var i = from
    while i + mark.count <= text.count {
      if text[i..<(i + mark.count)].elementsEqual(mark) { found = true }
      i += 1
    }
    if found { break }
  }
  let word = Array(line.utf8)
  var n = 0, i = 0
  while i + word.count <= text.count {
    if text[i..<(i + word.count)].elementsEqual(word) { n += 1 }
    i += 1
  }
  return n
}

/// The log on the framebuffer itself, with no compositor.
func alone(_ ns: Namespace) {
  check(within(20) { holds(status(ns), "\nframebuffer ") }, "the console draws on the framebuffer")
  guard let info = ns.readText("/dev/framebuffer/info"), let fb = Framebuffer(described: info),
    let pages = try? ns.memory("/dev/framebuffer/window", executable: false), let at = try? Framebuffer.map(fb, pages.vmo)
  else { return check(false, "the boot framebuffer is there") }
  check(holds(status(ns), "framebuffer \(fb.width)x\(fb.height)\n"), "all of it")
  Log.write("console-test: on the screen\n")
  check(within(10) { holds(ns.readText("/mnt/console/screen") ?? "", "console-test: on the screen") }, "a line logged now is in the grid")
  check(count(ns, "athanor: launcher") > 0, "and the boot's lines came before it")
  let format: PixelFormat = fb.bgr ? .rgbx888 : .bgr888x
  let (text, back) = (format.pixel(Palette.phosphor), format.pixel(Palette.background))
  func shown() -> (text: Int, back: Int, other: Int) {
    var n = (text: 0, back: 0, other: 0)
    for y in 0..<fb.height {
      for x in 0..<fb.width {
        let p = mmioRead32(at + (y * fb.stride + x) * 4) & 0xFF_FFFF
        if p == text { n.text += 1 } else if p == back { n.back += 1 } else { n.other += 1 }
      }
    }
    return n
  }
  let n = shown()
  note("pixels: \(n.text) of text, \(n.back) of background, \(n.other) others")
  check(n.text > 1000, "the screen shows text")
  check(n.back > n.text, "on the console's background")
  check(n.other == 0, "and nothing else")
  _ = consume pages
}

func windowed(_ ns: Namespace) {
  let onScreen = "console: the system log on the screen", inWindow = "console: the system log in a window"
  check(within(20) { holds(status(ns), "\nwindow ") }, "Radharc has the screen, and the console a window")
  check(count(ns, onScreen) >= 1, "the log was on the screen before it")
  let windows = count(ns, inWindow)
  check(windows >= 1, "and said it moved")
  check(holds(ns.readText("/svc/windows/list") ?? "", "System log"), "Radharc lists the window")

  check(ns.writeText("/svc/launcher/ctl", "kill windows\n"), "Radharc is ended")
  check(within(30) { count(ns, inWindow) > windows }, "the next Radharc gives the console a window")
  check(within(10) { holds(status(ns), "\nwindow ") }, "and it draws there")
  check(count(ns, onScreen) >= 2, "it had the screen back between them")

  check(ns.writeText("/svc/launcher/ctl", "kill console\n"), "the console is ended")
  check(within(30) { holds(status(ns), "\nwindow ") && count(ns, inWindow) >= 1 }, "the next console gives the screen up to Radharc")
  check(within(10) { holds(ns.readText("/svc/windows/list") ?? "", "System log") }, "and has its window")
}

@main struct ConsoleTest {
  static func main() {
    guard let ns = Namespace.process else { Process.fail("console-test: FAILED: no namespace") }
    if Startup.current.args.dropFirst().contains(where: { $0.utf8.elementsEqual("alone".utf8) }) { alone(ns) } else { windowed(ns) }
    Process.exit(code: finish())
  }
}
