// SPDX-License-Identifier: BSD-3-Clause

// terminal-test: rc in a terminal window, typed into through QEMU's keys
// (qemu.sh's `qemu: sendkey`), and the window's files, at /mnt/wsys:
// - winid, and the window's text: rc's prompt, `echo hi` and its output;
// - wdir after a `cd`, which rc writes at its prompt;
// - label, the window's title in Radharc's list;
// - Delete ending `sleep 100`, and the rest of its line; Escape holding a line until released;
// - wctl: its state, `move` and `resize` seen in it and in Radharc's list;
// - kbd: while open, the keys as messages, and none in the text;
// - terminal's wctl's `new`: a second window running a command in a
//   directory, gone when the command ends; `current` back to the first;
// - closing: a window with a command running asks first, and one whose rc
//   is at its prompt goes at once;
// - `exit`: rc ends and its window goes.

import IPC
import Node
import Radharc
import Sys
import VX

/// Keys, as QEMU's sendkey names them: a word's letters, `spc` between.
func keys(_ text: String) {
  var keys: [String] = []
  for c in text {
    switch c {
    case " ": keys.append("spc")
    case "/": keys.append("slash")
    case "-": keys.append("minus")
    case ";": keys.append("semicolon")
    case "&": keys.append("shift-7")
    case "|": keys.append("shift-backslash")
    case ">": keys.append("shift-dot")
    case "\n": keys.append("ret")
    default: keys.append(String(c))
    }
  }
  print("qemu: sendkey " + keys.joined(separator: " "))
}

/// Whether `text` holds `part` (bytes: Embedded Swift's String has no search).
func holds(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  guard p.count <= t.count else { return false }
  for i in 0...(t.count - p.count) where t[i] == p[0] && t[i..<(i + p.count)].elementsEqual(p) { return true }
  return false
}

/// Whether `text` ends in `part`.
func ends(_ text: String, _ part: String) -> Bool {
  let t = Array(text.utf8), p = Array(part.utf8)
  return p.count <= t.count && t[(t.count - p.count)...].elementsEqual(p)
}

/// The six fields of a wctl read: four numbers, the focus, the visibility.
func wctl(_ ns: Namespace, _ w: Int) -> [Substring] {
  guard var f = try? ns.open("/mnt/wsys/wsys/\(w)/wctl"), let b = try? f.read(offset: 0, max: 128) else { return [] }
  return String(decoding: b, as: UTF8.self).split(separator: " ")
}

/// Asks for the focused window to be closed, as its close box does.
func closeFocused(_ ns: Namespace) -> Bool {
  guard let l = (ns.readText("/svc/windows/list") ?? "").split(separator: "\n").first(where: { holds(String($0), " focused ") }),
    let id = l.split(separator: " ").first.flatMap({ UInt32($0) }), let ch = try? ns.connect("/svc/windows/windows")
  else { return false }
  var windows = RadharcIPC.WindowsClient(channel: ch)
  return (try? windows.close(id: id)) != nil
}

/// A small window's rc, closed while it runs a command and while it
/// doesn't. The question is wider than the window, so it is in a popup,
/// which Radharc's status lists.
func closing(_ ns: Namespace) {
  func asked() -> Bool { holds(ns.readText("/svc/windows/status") ?? "", "\npopup ") }
  func sleeps() -> Bool { holds(ns.readText("/svc/launcher/trace/procs") ?? "", " sleep\n") }
  func ready(_ w: Int) -> Bool {
    ends(ns.readText("/mnt/wsys/wsys/\(w)/text") ?? "", "% ") && wctl(ns, w).count == 6 && wctl(ns, w)[4] == "current"
  }
  let w3 = "/mnt/wsys/wsys/3", w4 = "/mnt/wsys/wsys/4"
  check(ns.writeText("/mnt/wsys/wctl", "new -dx 300 -dy 120"), "a small window opens")
  check(within(60) { ready(3) },
        "its rc is at its prompt, with the focus")
  // (Eight keys at a time: the keyboard's queue holds only so many.)
  keys("sleep 10")
  _ = within(60) { ends(ns.readText(w3 + "/text") ?? "", "% sleep 10") }
  keys("00\n")
  check(within(60) { sleeps() }, "rc runs sleep in it")
  check(closeFocused(ns) && within(60, asked), "asked to close, it asks about the command")
  print("qemu: sendkey esc")
  check(within(60) { !asked() }, "Escape takes the question away")
  check(sleeps() && ns.readText(w3 + "/winid") != nil, "the command and its window go on")
  check(closeFocused(ns) && within(60, asked), "asked again, it asks again")
  print("qemu: sendkey tab spc")
  check(within(60) { ns.readText(w3 + "/winid") == nil }, "End it closes the window")
  check(within(60) { !sleeps() }, "and the command has ended")
  check(ns.writeText("/mnt/wsys/wctl", "new -dx 300 -dy 120"), "another opens")
  check(within(60) { ready(4) },
        "its rc is at its prompt")
  check(closeFocused(ns) && within(60) { ns.readText(w4 + "/winid") == nil }, "with nothing running it closes unasked")
}

@main struct TerminalTest {
  static func main() {
    guard let ns = processNamespace() else {
      Log.error("terminal-test: FAILED: no namespace")
      Process.exit(code: 1)
    }
    let w1 = "/mnt/wsys/wsys/1"
    check(within(60) { ns.readText(w1 + "/winid") == "          1 " }, "terminal's first window, winid 1")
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
    /// A check on the window's text, which a failure shows the end of.
    func checkText(_ ok: Bool, _ what: String) {
      check(ok, what)
      if !ok { note("terminal-test: the text ends: \(String(decoding: Array(text().utf8).suffix(60), as: UTF8.self))") }
    }
    check(within(60) { ends(text(), "% ") }, "rc prompts in it")
    let state = wctl(ns, 1)
    check(state.count == 6 && state[4] == "current" && state[5] == "visible", "wctl says where it is, that it has the focus and is shown")

    type("echo hi\n")
    check(within(60) { ends(text(), "% echo hi\nhi\n% ") }, "what's typed goes to rc, and its output comes back")
    type("cd /lib\n")
    check(within(60) { ns.readText(w1 + "/wdir") == "/lib" }, "rc tells wdir its directory")

    // The clipboard, through the window's /dev/snarf, read on rc's line.
    type("echo snarfed >/dev/snarf\n")
    // (The prompt first: typed ahead of it, the next line would be shown before it.)
    checkText(within(60) { ends(text(), "% echo snarfed >/dev/snarf\n% ") }, "rc writes /dev/snarf")
    type("cat /dev/snarf\n")
    checkText(within(60) { ends(text(), "% cat /dev/snarf\nsnarfed\n% ") }, "and reads it back")

    // Its /bin holds the commands a person types.
    type("ls /bin\n")
    check(within(60) { ends(text(), "\n% ") && holds(text(), "\n/bin/sleep\n") }, "rc's /bin lists its commands")
    let bin = text()
    checkText(holds(bin, "\n/bin/rc\n") && holds(bin, "\n/bin/ls\n") && holds(bin, "\n/bin/plumb\n"), "rc's /bin has rc, ls and plumb")

    check(ns.writeText(w1 + "/label", "terminal test"), "label is written")
    check(within(60) { (ns.readText("/svc/windows/list") ?? "").split(separator: "\n").contains { ends(String($0), " terminal test") } },
          "and is the window's title")

    // (`going` comes once rc runs the line; a program it starts after the note ends too.)
    type("echo going; sleep 100; echo slept\n")
    checkText(within(60) { ends(text(), "echo slept\ngoing\n") }, "rc runs a line with a long sleep")
    print("qemu: sendkey delete")
    checkText(within(60) { ends(text(), "\ngoing\n% ") }, "Delete interrupts it, and the rest of its line isn't run")

    // The processes: ps lists the window's own rc, and kill's line, run by rc, ends one it started.
    type("ps\n")
    check(within(60) { ends(text(), "\n% ") && holds(text(), "% ps\n") && holds(text(), " Running  rc\n") && holds(text(), " terminal\n") }, "ps lists the processes")
    type("sleep 100 &\n")
    check(within(60) { holds(ns.readText("/svc/launcher/trace/procs") ?? "", " sleep\n") }, "rc runs sleep behind it")
    type("kill sleep | rc\n")
    check(within(60) { !holds(ns.readText("/svc/launcher/trace/procs") ?? "", " sleep\n") }, "kill's line ends it")
    checkText(within(60) { ends(text(), "% kill sleep | rc\n% ") }, "and rc prompts again")
    // What else its manifest gives a window: the network's files, and factotum, for the node's handshake.
    type("ls /net /svc/factotum\n")
    checkText(within(60) { ends(text(), "\n% ") && holds(text(), "/net/tcp\n") && holds(text(), "/net/cs\n") && holds(text(), "/net/dns\n") && holds(text(), "/svc/factotum/auth\n") },
              "the window has the network and factotum")

    // What a window runs, the launcher knows: its rc by name, and a program of rc's that crashes by its record.
    check(holds(ns.readText("/svc/launcher/trace/procs") ?? "", " rc\n"), "the launcher lists the window's rc")
    type("crash-victim null\n")
    checkText(within(60) { holds(text(), "% crash-victim null\n") && ends(text(), "\n% ") }, "a program crashes in the window, and rc goes on")
    check(within(60) { holds(ns.readText("/svc/launcher/crash") ?? "", "program=crash-victim") }, "and the launcher has its record")

    print("qemu: sendkey esc")
    type("echo held\n")
    _ = within(60) { ends(text(), "% echo held\n") }
    sleep(until: Clock.monotonic() + 500_000_000)
    checkText(ends(text(), "% echo held\n"), "Escape holds the line")
    print("qemu: sendkey esc")
    check(within(60) { ends(text(), "% echo held\nheld\n% ") }, "and Escape again sends it")

    check(ns.writeText(w1 + "/wctl", "move -minx 100 -miny 80"), "wctl takes move")
    check(within(60) {
      let s = wctl(ns, 1)
      return s.count == 6 && s[0] == "100" && s[1] == "80"
    }, "the window moves")
    check((ns.readText("/svc/windows/list") ?? "").split(separator: "\n").contains { holds(String($0), " 100 80 ") },
          "in Radharc's list too")
    check(ns.writeText(w1 + "/wctl", "resize -dx 500 -dy 300"), "wctl takes resize")
    check(within(60) {
      let s = wctl(ns, 1).compactMap { Int($0) }
      return s.count == 4 && s[2] - s[0] == 500 && s[3] - s[1] == 300
    }, "the window takes the size")
    check(!ns.writeText(w1 + "/wctl", "bottom"), "wctl refuses bottom")

    // kbd: the keys as messages, none in the text.
    if var kbd = try? ns.open(w1 + "/kbd") {
      let before = text()
      print("qemu: sendkey a")
      var got: [UInt8] = []
      let end = Clock.monotonic() + 5_000_000_000
      while Clock.monotonic() < end && !got.split(separator: 0).contains(where: { $0 == Array("K".utf8)[...] }) {
        guard let b = try? kbd.read(offset: 0, max: 256) else { break }
        got += b
      }
      let messages = got.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
      check(messages.contains("ka") && messages.contains("ca") && messages.contains("K"), "kbd has the key going down, its rune, and it coming up")
      sleep(until: Clock.monotonic() + 300_000_000)
      check(text() == before, "and the text has none of it")
      _ = consume kbd
    } else {
      check(false, "kbd opens")
    }

    // A second window from terminal's wctl.
    check(ns.writeText("/mnt/wsys/wctl", "new -cd /bin -dx 400 -dy 200 pwd; sleep 2"), "terminal's wctl takes new")
    var second: String? = nil
    check(within(60) {
      second = ns.readText("/mnt/wsys/wsys/2/text") ?? second
      return second == "/bin\n"
    }, "its command runs in its directory")
    if second != "/bin\n" { note("terminal-test: its text: \(second ?? "none")") }
    check(within(60) { ns.readText("/mnt/wsys/wsys/2/winid") == nil }, "and its window goes when it ends")
    closing(ns)
    check(ns.writeText(w1 + "/wctl", "current"), "wctl takes current")
    check(within(60) { wctl(ns, 1).count == 6 && wctl(ns, 1)[4] == "current" }, "the first window has the focus again")

    type("exit\n")
    check(within(60) { ns.readText(w1 + "/winid") == nil }, "exit ends rc, and its window goes")
    check(!holds(ns.readText("/svc/windows/list") ?? "", " terminal test"), "from Radharc's list too")
    Process.exit(code: finish())
  }
}
