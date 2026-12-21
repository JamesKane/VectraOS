// SPDX-License-Identifier: BSD-3-Clause

// vt: a terminal in a window (vt(1)): rc runs in a namespace of its own with this program's tree at /mnt/term, so what it writes to dev/cons is
// shown on a screen (TerminalCore's) and what is typed in the window comes back to it a line at a time, echoed here, with Backspace to edit.
// With arguments (`-c COMMAND`) they are rc's. When rc has ended its screen stays. With the plumber in its namespace it reads the `edit` port: a
// document plumbed there (a text file opened from Tracker) is shown on the screen, a line naming it and then its text.

import IPC
import Kit
import KitPlatform
import Node
import Sys
import TerminalApp
import TerminalCore
import TextLayout

/// The terminal's line discipline: what is typed is echoed to the screen and kept as a line, which dev/cons gives rc when Enter ends it.
final class Cons: TerminalLink, @unchecked Sendable {
  let lock = Lock()
  var line: [UInt8] = []
  var ready: [UInt8] = []
  var escape = 0
  var model: TerminalModel?
  var wake: @Sendable () -> Void = {}
  var lineReady: () -> Void = {}

  func resize(columns: Int, rows: Int) {}

  /// Typed bytes (the model sends what xterm would): echoed, edited, and a finished line made ready for rc.
  func write(_ bytes: [UInt8]) {
    var echo: [UInt8] = []
    var finished = false
    lock.withLock {
      for b in bytes {
        if escape == 1 { escape = b == 0x5b || b == 0x4f ? 2 : 0; continue }
        if escape == 2 { if b >= 0x40 && b <= 0x7e { escape = 0 }; continue }
        switch b {
        case 0x1b: escape = 1
        case 0x0d, 0x0a:
          echo += [0x0d, 0x0a]
          ready += line
          ready.append(0x0a)
          line = []
          finished = true
        case 0x7f, 0x08:
          while let last = line.popLast() {
            if last & 0xc0 != 0x80 { echo += [0x08, 0x20, 0x08]; break }
          }
        default:
          if b >= 0x20 { line.append(b); echo.append(b) }
        }
      }
    }
    if !echo.isEmpty { model?.deliver(echo); wake() }
    if finished { lineReady() }
  }

  /// What rc reads: a finished line, or nothing yet.
  func take(_ max: Int) -> [UInt8]? {
    lock.withLock {
      if ready.isEmpty { return nil }
      let n = min(max, ready.count)
      let out = Array(ready[0..<n])
      ready.removeFirst(n)
      return out
    }
  }
}

func run(_ started: Startup) throws -> UInt64 {
  guard let image = started.take(HandleType.bootfs) else { return 0xe001 }
  let imageRaw = image.release()
  let bootfs = try Bootfs.map(imageRaw, me: Process.own)
  let ns = Namespace()
  var mounts: [(name: String, handle: UInt64)] = []
  var i: UInt32 = 0
  while let h = started.take(HandleType.nsDir, argument: i) {
    // The mount's name is read from `started` where it is used, and told apart by its bytes in a static function (a short String compared
    // or made here came out corrupt on arm64: CLAUDE.md, toolchain pitfalls).
    let at = Int(i)
    let kind = at < started.names.count ? mountKind(started.names[at]) : 0
    if kind == 1 {
      try ns.mount(h, at: started.names[at])
    } else if kind == 2 {
      mounts.append((started.names[at], try h.duplicate(Rights.call | Rights.grant).release()))
      try ns.mount(h, at: started.names[at])
    } else {
      mounts.append((at < started.names.count ? started.names[at] : "", h.release()))
    }
    i += 1
  }
  var args = Array(started.args.dropFirst())
  args.insert("rc", at: 0)

  let session = try Session()
  session.appName = "vt"
  session.loadFonts(ns)
  let painter = Painter(theme: session.theme, fonts: session.fonts)
  let style = session.theme.style("terminal")
  let cons = Cons()
  let model = TerminalModel(link: cons, theme: session.theme, cell: CellMetrics(width: painter.measure("M", style), height: painter.lineHeight(style)))
  cons.model = model
  cons.wake = session.waker
  try session.open(ns, model, width: 640, height: 400)

  // The tree rc sees at /mnt/term: dev/cons.
  let tree = Tree()
  let view = tree.makeView()
  _ = view.directory("dev")
  let wake = session.waker
  let node = view.stream("dev/cons", NodeStream(take: { cons.take($0) }, write: { bytes throws(NodeError) -> UInt32? in
    model.deliver(bytes)
    wake()
    return UInt32(bytes.count)
  }))
  cons.lineReady = { tree.ready(node) }
  ipcOnGone = { session, node in if session != 0 { tree.sessionEnded(session, node: node) } }
  ipcOnAttach = { session, node in tree.sessionAttached(session, node: node) }
  let endpoint = sys(Call.endpointCreate)
  if endpoint.status != 0 { return 4 }
  let service = IPCService(endpoint: Handle(raw: endpoint.r1), rootNode: view.base.id)
  var server = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
  server.connection.deferral = tree.deferral
  ipcAfterServe = { tree.commitWaits() }
  _ = try Thread.spawn { try? service.serve(&server) }.release()
  let term = try service.mint(node: view.base.id)

  let ended = Locked<Bool>(false)
  let programArgs = args
  let mountsCopy = mounts
  let termRaw = term.release()
  _ = try Thread.spawn {
    do throws(Status) {
      let child = try Spawn.load(bootfs, "athanor/rc", me: Process.own, sched: Process.sched, authority: 3)
      var block = StartupBuilder()
      block.args = programArgs
      block.add(HandleType.bootfs, raw: try child.give(imageRaw, rights: (1 << 8) | Rights.grant.bits))
      var k: UInt32 = 0
      for m in mountsCopy {
        block.names.append(m.name)
        block.add(HandleType.nsDir, argument: k, raw: try child.give(m.handle, rights: Rights.call.bits | Rights.grant.bits))
        k += 1
      }
      block.names.append("/mnt/term")
      block.add(HandleType.nsDir, argument: k, raw: try child.give(termRaw, rights: Rights.call.bits | Rights.grant.bits))
      try child.start(block)
      _ = child.exitCode()
    } catch {
      Log.write("athanor: vt: can't start rc\n")
    }
    ended.withLock { $0 = true }
    wake()
  }.release()

  // The plumber's `edit` port, where the namespace has the plumber: a document plumbed there is shown on the screen, a line naming it and
  // then its text, as cat(1) would print it.
  let shown = Locked<(path: [UInt8], first: [UInt8])?>(nil)
  if let cap = try? ns.connect("/svc/plumber/edit") {
    let raw = cap.release()
    _ = try Thread.spawn {
      guard var port = try? NodeIPC.NodeClient(capability: Handle(raw: raw)) else { return }
      while let bytes = try? port.read(offset: 0, max: 1 << 16) {
        guard let path = plumbedData(bytes), let text = document(ns, path) else { continue }
        model.deliver(terminalLines([0x0d, 0x0a] + path + [0x3a, 0x0a] + text + [0x0a]))
        shown.withLock { $0 = (path, firstLine(text)) }
        wake()
      }
    }.release()
  }

  var checked = false, typedSeen = false
  session.afterFrame = {
    if let s = shown.withLock({ $0 }) {
      var sawPath = false, sawText = s.first.isEmpty
      for r in 0..<model.screen.rows {
        let row = Array(model.screen.text(row: r).utf8)
        if contains(row, s.path) { sawPath = true }
        if contains(row, s.first) { sawText = true }
      }
      if sawPath && sawText {
        shown.withLock { $0 = nil }
        Log.write("athanor: vt: opened " + String(decoding: s.path, as: UTF8.self) + "\n")
      }
    }
    if !typedSeen {
      for r in 0..<model.screen.rows where has(model.screen.text(row: r), "athanor-typed") {
        typedSeen = true
        Log.write("athanor: vt: screen shows athanor-typed\n")
        break
      }
    }
    if !checked, ended.withLock({ $0 }) && args.count > 1 {
      for r in 0..<model.screen.rows where has(model.screen.text(row: r), "athanor-vt-ok") {
        checked = true
        Log.write("athanor: vt: screen shows athanor-vt-ok\n")
        break
      }
    }
    return false
  }
  session.run()
  return 0
}

/// 1 for "/svc/windows" (vt's own), 2 for "/bootfs", "/data" and "/svc/plumber" (vt's and rc's), 0 for any other name (rc's); compared by bytes.
func mountKind(_ name: String) -> Int {
  var bytes: [UInt8] = []
  for b in name.utf8 { bytes.append(b) }
  var k = 0
  while k < 4 {
    let want: StaticString = k == 0 ? "/svc/windows" : k == 1 ? "/bootfs" : k == 2 ? "/data" : "/svc/plumber"
    var same = want.utf8CodeUnitCount == bytes.count
    var j = 0
    while same && j < bytes.count { if want.utf8Start[j] != bytes[j] { same = false }; j += 1 }
    if same { return k == 0 ? 1 : 2 }
    k += 1
  }
  return 0
}

/// A plumb(6) message's data (after six lines), or nil if the bytes aren't one.
func plumbedData(_ bytes: [UInt8]) -> [UInt8]? {
  var lines = 0
  var i = 0
  while i < bytes.count && lines < 6 {
    if bytes[i] == 0x0A { lines += 1 }
    i += 1
  }
  return lines == 6 && i < bytes.count ? Array(bytes[i...]) : nil
}

/// A document's first 64 KiB, or nil if it can't be read.
func document(_ ns: Namespace, _ path: [UInt8]) -> [UInt8]? {
  guard var file = try? ns.open(String(decoding: path, as: UTF8.self)) else { return nil }
  var out: [UInt8] = []
  while out.count < 65536, let chunk = try? file.read(offset: UInt64(out.count), max: UInt32(65536 - out.count)), !chunk.isEmpty {
    out += chunk
  }
  return out
}

/// Text for the screen: each line feed after a carriage return.
func terminalLines(_ text: [UInt8]) -> [UInt8] {
  var out: [UInt8] = []
  out.reserveCapacity(text.count + text.count / 16)
  for b in text {
    if b == 0x0A, out.last != 0x0D { out.append(0x0D) }
    out.append(b)
  }
  return out
}

/// A text's first line that isn't empty, at most 32 bytes of it.
func firstLine(_ text: [UInt8]) -> [UInt8] {
  for line in text.split(separator: 0x0A) {
    var l = Array(line.prefix(32))
    while l.last == 0x0D || l.last == 0x20 { l.removeLast() }
    if !l.isEmpty { return l }
  }
  return []
}

func contains(_ t: [UInt8], _ n: [UInt8]) -> Bool {
  if n.isEmpty { return true }
  if t.count < n.count { return false }
  var i = 0
  while i + n.count <= t.count {
    var j = 0
    while j < n.count && t[i + j] == n[j] { j += 1 }
    if j == n.count { return true }
    i += 1
  }
  return false
}

func has(_ text: String, _ needle: StaticString) -> Bool {
  let n = Array(needle.withUTF8Buffer { Array($0) })
  let t = Array(text.utf8)
  if n.isEmpty { return true }
  if t.count < n.count { return false }
  var i = 0
  while i + n.count <= t.count {
    var j = 0
    while j < n.count && t[i + j] == n[j] { j += 1 }
    if j == n.count { return true }
    i += 1
  }
  return false
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do {
    let started = try Startup.run(at: startup)
    Process.exit(code: try run(started))
  } catch { Log.write("athanor: vt: FAILED\n"); Process.exit(code: 1) }
}
