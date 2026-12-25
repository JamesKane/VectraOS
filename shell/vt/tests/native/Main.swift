// SPDX-License-Identifier: BSD-3-Clause

// vt-test: vt taking over a terminal window to run a program that
// wants xterm, which is vt-test itself, as `/bin/vt-test child`.
// - The driver types `vt /bin/vt-test child` into terminal's first window, through
//   QEMU's keys; while vt runs, Radharc lists no new window (vt draws in
//   the window's surface), and the window's text is unchanged; it types
//   the Up arrow and `q`.
// - The child, in vt: `TERM` and the screen's size from its environment;
//   colours, cursor addressing, a move back over what it wrote; the
//   alternate screen and application cursor keys, where it reads its keys
//   until `q`; then the main screen again, where it writes what it read.
// - vt leaves the main screen in the window as text: the driver finds the
//   child's lines there, its keys as xterm sent them (Up as ESC O A), and
//   none of the alternate screen's; then rc has the window back, and
//   `echo back` works.

import FDIO
import Node
import Sys
import TDFloor
import TDNative
import VX

/// Keys, as QEMU's sendkey names them.
func keys(_ text: String) {
  var keys: [String] = []
  for c in text {
    switch c {
    case " ": keys.append("spc")
    case "-": keys.append("minus")
    case "/": keys.append("slash")
    case "'": keys.append("apostrophe")
    case "A"..."Z": keys.append("shift-" + String(c).lowercased())
    case "@": keys.append("shift-2")
    case "{": keys.append("shift-bracket_left")
    case "}": keys.append("shift-bracket_right")
    case ">": keys.append("shift-dot")
    case ";": keys.append("semicolon")
    case "\n": keys.append("ret")
    default: keys.append(String(c))
    }
  }
  print("qemu: sendkey " + keys.joined(separator: " "))
}

/// Whether `text` ends in `part` (bytes).
func ends(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  return p.count <= t.count && t[(t.count - p.count)...].elementsEqual(p)
}

/// Written to stdout, at once.
func out(_ s: String) {
  let b = Array(s.utf8)
  _ = b.withUnsafeBytes { td_stdout_write($0.baseAddress!, $0.count) && td_stdout_flush() }
}

/// The screen's size, COLUMNSxLINES, from where the cursor stops past its
/// corner: `ESC [ row ; column R`.
func measure() -> String {
  out("\u{1B}[999;999H\u{1B}[6n")
  var reply: [UInt8] = []
  var b: UInt8 = 0
  while reply.last != 0x52, withUnsafeMutableBytes(of: &b, { td_stdin_read($0.baseAddress!, 1) }) == 1 { reply.append(b) }
  let f = String(decoding: reply.drop { $0 != 0x5B }.dropFirst().dropLast(), as: UTF8.self).split(separator: ";")
  return f.count == 2 ? "\(f[1])x\(f[0])" : "?"
}

/// The program vt runs.
func child() -> Never {
  let ns = processNamespace()
  let term = ns?.getenv("TERM") ?? ""
  let columns = ns?.getenv("COLUMNS") ?? "", lines = ns?.getenv("LINES") ?? ""
  out("\u{1B}[2J\u{1B}[H\u{1B}[31mred\u{1B}[m plain\r\n")
  out("\u{1B}[3;5Hat three five\r\n")
  out("abcdef\u{1B}[3Dxy\r\n")
  out("term \(term) size \(columns)x\(lines)\r\n")
  // The alternate screen, application cursor keys: keys until q; at r,
  // the screen's size, measured as programs do: the cursor sent past the
  // corner, then asked where it is (DSR 6).
  out("\u{1B}[?1049h\u{1B}[?1h\u{1B}[Halternate\r\n")
  var keys: [UInt8] = []
  var measured: [String] = [measure()]
  // What it has done, said in its window's label (the driver reads it): the driver types a key when this says the
  // last one was taken, so no time is guessed.
  func say(_ state: String) { _ = ns?.writeText("/dev/label", "vt-test " + state) }
  say("alternate")
  var buffer = [UInt8](repeating: 0, count: 64)
  reading: while true {
    let n = buffer.withUnsafeMutableBytes { td_stdin_read($0.baseAddress!, $0.count) }
    guard n > 0 else { break }
    for b in buffer[0..<n] {
      if b == 0x72 {
        // The window was resized before this key: vt's view follows when it hears, so ask until the size differs.
        var again = measure()
        for _ in 0..<1000 where again == measured[0] {
          sleep(until: Clock.monotonic() + 10_000_000)
          again = measure()
        }
        measured.append(again)
        say("measured")
        continue
      }
      keys.append(b)
      say("keys \(keys.count)")
      if b == 0x71 { break reading }
    }
  }
  let shown = keys.map { $0 == 0x1B ? "ESC" : $0 < 0x20 ? "^" + String(decoding: [$0 + 0x40], as: UTF8.self) : String(decoding: [$0], as: UTF8.self) }
  out("\u{1B}[?1l\u{1B}[?1049l")
  out("keys \(shown.joined(separator: " "))\r\n")
  out("measured \(measured.joined(separator: " "))\r\n")
  Process.exit(code: 0)
}

@main struct VtTest {
  static func main() {
    if Startup.current.args.dropFirst().first == "child" { child() }
    if Startup.current.args.dropFirst().first == "may" {
      out(Programs.allowed || Startup.current.take(HandleType.bootfs) != nil ? "it may start programs\n" : "it may start none\n")
      Process.exit(code: 0)
    }
    guard let ns = processNamespace() else {
      Log.error("vt-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    let w1 = "/mnt/wsys/wsys/1"
    func text() -> String { ns.readText(w1 + "/text") ?? "" }
    /// A line typed at the prompt, eight keys at a time, each shown before the next: the keyboard's queue holds only so many, and QEMU
    /// drops what doesn't fit.
    func type(_ line: String) {
      let bytes = Array(line.utf8.dropLast())
      var at = 0
      while at < bytes.count {
        let next = min(at + 8, bytes.count)
        keys(String(decoding: bytes[at..<next], as: UTF8.self))
        at = next
        if !within(60, { ends(text(), "% " + String(decoding: bytes[..<at], as: UTF8.self)) }) { break }
      }
      keys("\n")
    }
    func listed() -> Int { (ns.readText("/svc/windows/list") ?? "").split(separator: "\n").count }
    check(within(60) { ends(text(), "% ") }, "rc prompts in terminal's window")
    let windows = listed()
    type("vt /bin/vt-test child\n")
    check(within(60) { ends(text(), "% vt /bin/vt-test child\n") }, "vt is run")
    // The child says in the window's label that it is in its alternate screen, reading keys.
    func labelIs(_ state: String) -> Bool {
      Array((ns.readText(w1 + "/label") ?? "").utf8.filter { $0 != 0x0A }) == Array(("vt-test " + state).utf8)
    }
    check(within(60) { labelIs("alternate") }, "the child is in its alternate screen")
    check(listed() == windows, "vt opens no window of its own")
    check(ends(text(), "% vt /bin/vt-test child\n"), "the window's text is untouched while vt has it")
    // The window resized while vt has it: the view takes the new size.
    check(ns.writeText(w1 + "/wctl", "resize -dx 400 -dy 260"), "the window is resized")
    print("qemu: sendkey r")
    check(within(60) { labelIs("measured") }, "the child measured the resized screen")
    print("qemu: sendkey up")
    check(within(60) { labelIs("keys 3") }, "the child took Up's three bytes")
    print("qemu: sendkey q")
    check(within(60) { ends(text(), "% ") }, "the program ends, and so does vt")
    let lines = text().split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
    func has(_ l: String) -> Bool {
      let ok = lines.contains(l)
      if !ok { note("vt-test: no line \(l)") }
      return ok
    }
    check(has("red plain"), "colours drawn, none of their sequences left")
    check(has("    at three five"), "cursor addressing")
    check(has("abcxyf"), "a move back over what was written")
    check(lines.contains { $0.hasPrefix("term xterm-256color size ") && !$0.hasSuffix(" size x") },
          "TERM and the screen's size in the program's environment")
    check(has("keys ESC O A q"), "Up as xterm sends it in application cursor mode, and q")
    // Its size as the environment said, then smaller with the window.
    let size = lines.first { $0.hasPrefix("term ") }.map { String($0.split(separator: " ").last ?? "") } ?? ""
    let measured = lines.first { $0.hasPrefix("measured ") }.map { $0.split(separator: " ").dropFirst().map { String($0) } } ?? []
    note("vt-test: COLUMNSxLINES \(size), measured \(measured.joined(separator: " "))")
    check(size == "80x24", "a new window has 80 by 24 cells under its menu bar")
    check(measured.count == 2 && measured[0] == size, "the screen is the size the environment says")
    let dims = measured.map { $0.split(separator: "x").compactMap { Int($0) } }
    check(dims.count == 2 && dims[1].count == 2 && dims[0].count == 2 && dims[1][0] < dims[0][0] && dims[1][1] < dims[0][1],
          "and follows the window when it is resized")
    check(!lines.contains("alternate"), "the alternate screen goes with the program")
    type("echo back\n")
    check(within(60) { ends(text(), "% echo back\nback\n% ") }, "rc has the window back")
    // vt gives a shell the right to start programs: cat, started by rc, says through the window's label what vt's environment is.
    type("vt rc -c 'cat /env/TERM >/dev/label'\n")
    check(within(60) { Array((ns.readText(w1 + "/label") ?? "").utf8).starts(with: "xterm-256color".utf8) }, "vt runs a shell, which starts a program")
    check(within(60) { ends(text(), "/dev/label'\n% ") }, "and the shell's end is vt's")
    // The right is the boot image's vt's, not the name's: another program bound there has none.
    type("@{rfork n; bind /bin/vt-test /bin/vt; vt may}\n")
    check(within(60) { ends(text(), "\nit may start none\n% ") }, "another program at /bin/vt may start none")
    Process.exit(code: finish())
  }
}
