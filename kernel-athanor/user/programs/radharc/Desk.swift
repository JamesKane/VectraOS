// SPDX-License-Identifier: BSD-3-Clause

// Radharc's workspaces off its lock (D116), and the gated `shortcuts`
// (D111, from todhchai's M6k k6b and k6c).
//
// The scene keeps the workspaces (lib's Workspaces.swift) and says when a
// tiled one needs its layout asked. One worker thread does what mustn't
// happen under the lock: it calls layouts, each a process that registered
// a `Layout` channel at `layout` and holds no state, with a deadline, and
// hands the scene their frames; and it writes Settings (`Workspaces`,
// `Frames`, `Grants`). A layout that is gone or late leaves the frames as
// they are; one registering under a name already held replaces it.
//
// The verbs (`windows`'s typed ones and `ctl`'s words, one handler) show
// a workspace, send a window to one, set one's mode or layout, and pass a
// verb to the shown one's layout.
//
// `shortcuts` is in the tree of a client whose manifest grants it, and is
// served once the user allowed it: an answer kept in Grants (`always`),
// or given this session; with neither, Radharc asks on its own prompt and
// holds the channel meanwhile. A recorded grant revoked (Settings follows
// Grants) closes the channels it opened.

import IPC
import Kbdfs
import NdbFile
import Node
import Radharc
import Settings
import Sys
import Themes

/// The work the worker does, in order.
enum DeskJob {
  case register(UInt64)
  /// The app's last frame (spatial memory), read off the lock, for a window that named its app.
  case place(window: UInt32, app: String)
  case arrange(Int)
  case act(Int, String)
  case store(area: String, name: String, value: SettingValue)
  /// A gated service the user allowed: served off the lock.
  case serve(GatedAsk)
  /// The theme Settings hold for the workspace shown (D119).
  case theme
}

/// A gated service's channel held while its question is up.
final class GatedAsk: @unchecked Sendable {
  let id: UInt64
  let client: String
  let service: String
  var raw: UInt64
  let serve: (UInt64, Bool) -> Void
  var recorded = false
  init(id: UInt64, client: String, service: String, raw: UInt64, serve: @escaping (UInt64, Bool) -> Void) {
    self.id = id
    self.client = client
    self.service = service
    self.raw = raw
    self.serve = serve
  }
}

/// A registered layout's channel: only the worker calls it.
final class LayoutConn {
  let name: String
  var client: RadharcIPC.LayoutClient
  init(name: String, client: consuming RadharcIPC.LayoutClient) {
    self.name = name
    self.client = client
  }
}

/// One reader of `events`: the lines not yet read.
final class ThemeReader: @unchecked Sendable {
  var bytes: [UInt8] = []
}

/// A client's tree the theme tree is in: its `events` node and its `resolved` memory.
final class ThemeView: @unchecked Sendable {
  let view: NodeTree
  let events: TreeNode
  var resolved: TreeNode?
  init(view: NodeTree, events: TreeNode) {
    self.view = view
    self.events = events
  }
}

/// The theme tree (theming.md §3), in every client's tree at `theme`: `active` (the theme in force), `themes/` (each installed theme's
/// file), `ctl` (ThemeControl's commands, for a client granted `manage`; a read gives why the last one was refused), `events` (a line a
/// change, each reader its own) and `resolved` (the theme in force as one wire message, Memory to map). A change redraws the decorations.
final class ThemeTree: @unchecked Sendable {
  let lock = Lock()
  let publishLock = Lock()
  var control: ThemeControl
  let state: State
  var readers: [ThemeReader] = []
  var views: [ThemeView] = []
  /// The themes it can load: fixed when it starts.
  let names: [String]

  init(state: State, control: ThemeControl) {
    self.state = state
    self.control = control
    names = control.names
  }

  /// Puts the tree in `tree`: all but `ctl` for a client that may not change the theme for the whole desk.
  func attach(_ tree: NodeTree, manage: Bool) {
    for t in control.installed { _ = tree.file("theme/themes/" + t.name, Array(t.text)) }
    _ = tree.text("theme/active", read: { self.lock.withLock { self.control.active } })
    let events = tree.stream("theme/events", NodeStream(perChannel: {
      let reader = ThemeReader()
      self.lock.withLock { self.readers.append(reader) }
      return NodeStreamChannel(take: { max in
        self.lock.withLock { () -> [UInt8]? in
          guard !reader.bytes.isEmpty else { return nil }
          let n = min(max, reader.bytes.count)
          defer { reader.bytes.removeFirst(n) }
          return Array(reader.bytes[..<n])
        }
      }, closed: { self.lock.withLock { self.readers.removeAll { $0 === reader } } })
    }))
    if manage {
      _ = tree.text("theme/ctl", read: { self.lock.withLock { self.control.refusal.map { $0 + "\n" } ?? "" } },
                    write: { (text: String) throws(NodeError) in try self.command(text) })
    }
    let v = ThemeView(view: tree, events: events)
    lock.withLock { views.append(v) }
    publishResolved(only: v)
  }

  func installed(_ name: String) -> Bool { names.contains { same($0, name) } }

  /// The theme Settings hold (D119): in force if it changed.
  func settle(theme: String, highContrast: Bool, knobs: [(name: String, value: String)]) {
    let changed = lock.withLock { () -> Bool in
      do throws(ThemeCommandError) { return try control.settle(theme: theme, highContrast: highContrast, knobs: knobs) } catch {
        print("radharc: theme: \(error.reason)")
        return false
      }
    }
    if changed { publish() }
  }

  /// A ctl write: the theme changes, or the write fails and its readers hear why.
  func command(_ text: String) throws(NodeError) {
    let refused = lock.withLock { () -> String? in
      do throws(ThemeCommandError) {
        _ = try control.command(text)
        // What it set is kept as Settings' (D119): the theme, high contrast, the accent.
        let w = text.utf8.split(whereSeparator: { $0 == 0x20 || $0 == 0x0A }).map { String(decoding: $0, as: UTF8.self) }
        var keep: (String, SettingValue)?
        if w.count == 2, same(w[0], "load") {
          keep = (Settings.theme.name, .string(w[1]))
        } else if w.count == 2, same(w[0], "contrast") {
          keep = (Settings.highContrast.name, .bool(same(w[1], "on")))
        } else if w.count == 3, same(w[0], "knob"), same(w[1], "accent") {
          let v = w[2].utf8.starts(with: "accent.".utf8) ? String(decoding: w[2].utf8.dropFirst(7), as: UTF8.self) : "theme"
          keep = (Settings.accent.name, .string(v))
        }
        if let keep { state.lock.withLock { state.desk.ask(.store(area: "Appearance", name: keep.0, value: keep.1)) } }
        return nil
      } catch {
        tell("refused \(error.reason)\n")
        return error.reason
      }
    }
    guard refused == nil else {
      print("radharc: theme: \(refused!)")
      throw .invalid
    }
    // Off the write: this runs inside the tree's lock, and the publish puts `resolved` in the trees.
    state.later { self.publish() }
  }

  /// To every reader of `events` (under the lock): off it, the readers' held calls are answered.
  func tell(_ line: String) {
    for r in readers { r.bytes += Array(line.utf8) }
    for v in views { state.later { v.view.ready(v.events) } }
  }

  /// `resolved` in `v`, or in every tree.
  func publishResolved(only: ThemeView?) {
    let wire = lock.withLock { RadharcIPC.ResolvedTheme(control.theme, generation: control.generation).encoded() }
    guard let wire else {
      print("radharc: theme: the resolved theme is larger than a message")
      return
    }
    let targets = only.map { [$0] } ?? lock.withLock { views }
    for v in targets {
      do throws(Status) {
        let memory = try Memory.create(pages: UInt64((wire.count + 4095) / 4096))
        let m = try Mapping(memory, length: UInt64(wire.count))
        m.write(wire, at: 0)
        if let node = v.resolved { v.view.setMemory(node, memory, size: UInt64(wire.count)) }
        else { v.resolved = v.view.memory("theme/resolved", memory, size: UInt64(wire.count), executable: false) }
      } catch {
        print("radharc: theme: can't keep the resolved theme: \(error.rawValue)")
      }
    }
  }

  /// The theme in force out: `resolved`, the decorations, and a line to `events`.
  func publish() {
    // One at a time, from the snapshot to `setTheme`: a ctl write and Settings' change both publish, from threads of their own.
    publishLock.lock()
    defer { publishLock.unlock() }
    let (theme, generation, line) = lock.withLock { () -> (Theme, UInt64, String) in
      let c = control
      let line = "theme \(c.name) variant \(c.variant ?? "none") generation \(c.generation)"
      tell(line + "\n")
      return (c.theme, c.generation, line)
    }
    publishResolved(only: nil)
    state.lock.withLock { state.setTheme(theme, generation: generation) }
    state.wake()
    print("radharc: \(line)")
  }
}

/// Runs `body` when dropped: a server's end.
final class OnGone: @unchecked Sendable {
  let body: () -> Void
  init(_ body: @escaping () -> Void) { self.body = body }
  deinit { body() }
}

final class Desk: @unchecked Sendable {
  /// The theme tree (D119), and the workspace whose theme was settled.
  var themes: ThemeTree?
  var themedSpace = 0
  /// Rung when there's work (no handle if it couldn't be made: then
  /// nothing is arranged or kept).
  let bell: Counter = (try? Counter.create())!
  var jobs: [DeskJob] = []
  /// The Settings writes asked and not yet stored (`.store` jobs, queued or running).
  var writes = PendingWrites()
  /// The layouts registered, by name (the worker keeps their channels),
  /// and those replaced by another of their name.
  var layouts: [String] = []
  var replaced = 0
  /// Verbs layouts refused, and calls that failed or were late.
  var refused = 0
  var failed = 0
  /// The mode switch's budget (desktop.mode_switch): the latch count at
  /// the verb, whether the new frames are in, and the last switch's
  /// frames.
  var switchAt: Int?
  var switchIn = false
  var switchFrames = 0
  var switches = 0
  /// Chords and their holders (`shortcuts`): each holder's presses not
  /// sent yet, and whether a recorded grant let it in; keys a chord took,
  /// whose key-ups and repeats are taken too.
  var chords: [(id: UInt32, chord: RadharcIPC.Chord, holder: UInt64)] = []
  var holders: [(key: UInt64, server: UInt64, client: String, recorded: Bool, pressed: [UInt32], flow: EventFlow)] = []
  /// The holders of `capture` (D210): whether a recorded grant let each in.
  var captors: [(key: UInt64, server: UInt64, client: String, recorded: Bool)] = []

  /// The `capturing` file: the holders' names, one to a line in the order they came, or `none`.
  func capturingText() -> String {
    var text = ""
    for c in captors {
      text += c.client
      text += "\n"
    }
    return text.isEmpty ? "none\n" : text
  }
  var nextChord: UInt32 = 0
  var consumed: [UInt16] = []
  var chordsPressed = 0

  /// A key came up where chords aren't matched (the lock screen, the prompt): one a chord took when it went down is no
  /// longer held, or its next plain press would be taken as a repeat.
  func released(_ e: InputEvent) {
    guard e.kind == .keyUp, let i = consumed.firstIndex(of: e.code) else { return }
    consumed.remove(at: i)
  }
  /// Gated questions up, and what the user allowed this session.
  var asking: [GatedAsk] = []
  var session: [String] = []
  /// Radharc's namespace, for Settings (set once, before serving).
  var ns: Namespace?

  func ask(_ job: DeskJob) {
    // One arrange of a workspace waiting is enough.
    if case .arrange(let n) = job, jobs.contains(where: { if case .arrange(n) = $0 { true } else { false } }) { return }
    if case .store(let area, _, _) = job { writes.asked(area) }
    jobs.append(job)
    try? bell.add(1)
  }

  func next() -> DeskJob? { jobs.isEmpty ? nil : jobs.removeFirst() }

  /// A latch: a mode switch whose frames are in has taken this many.
  func latched(_ latches: Int) {
    guard let at = switchAt, switchIn else { return }
    switchFrames = latches - at
    switches += 1
    switchAt = nil
  }

  /// A prompt answered: one of the gated questions? Allowed, it's served
  /// (and an `always` recorded), off the lock; denied, closed.
  func answered(_ id: UInt64, _ reply: [UInt8]) -> Bool {
    guard let i = asking.firstIndex(where: { $0.id == id }) else { return false }
    let a = asking.remove(at: i)
    if reply.starts(with: "always".utf8) {
      a.recorded = true
      ask(.store(area: Grants.area, name: Grants.name(a.client, a.service), value: .bool(true)))
      ask(.serve(a))
    } else if reply.starts(with: "session".utf8) || reply.starts(with: "once".utf8) {
      session.append(a.client + "." + a.service)
      ask(.serve(a))
    } else {
      // refused: the session is left without the service (its calls are denied)
      print("radharc: \(a.client) was refused \(a.service)")
    }
    return true
  }

  /// Whether the user allowed `client` `service` this session.
  func allowed(_ client: String, _ service: String) -> Bool {
    session.contains { same($0, client + "." + service) }
  }
}

func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

/// The worker: layouts called, frames applied, Settings written.
func runDesk(_ state: State, _ ns: Namespace) {
  var conns: [LayoutConn] = []
  var seen: Int64 = 0
  while true {
    guard (try? state.desk.bell.wait(until: seen + 1)) != nil else { return }
    seen = state.desk.bell.read()
    while let job = state.lock.withLock({ state.desk.next() }) {
      switch job {
      case .register(let raw):
        var client = RadharcIPC.LayoutClient(channel: Handle(raw: raw))
        guard let name = try? client.name(), !name.isEmpty else { continue }
        // One of its name already: replaced, and told to retire (D122).
        for old in conns where same(old.name, name) {
          try? old.client.retire()
          state.lock.withLock { state.desk.replaced += 1 }
        }
        conns.removeAll { same($0.name, name) }
        conns.append(LayoutConn(name: name, client: client))
        print("radharc: layout \(name)")
        state.lock.withLock {
          state.desk.layouts = conns.map { $0.name }
          for (i, s) in state.scene.spaces.enumerated() where s.mode == .tile && same(s.layout, name) {
            state.desk.ask(.arrange(i + 1))
          }
        }
      case .place(let id, let app):
        guard let kept = keptFrame(app, ns) else { continue }
        state.lock.withLock {
          placeAtKept(id, app, kept, state)
          state.noteChanges()
          state.wake()
        }
      case .arrange(let n):
        guard let t = state.lock.withLock({ state.scene.tiling(n) }) else { continue }
        guard let c = conns.first(where: { same($0.name, t.layout) }) else { continue }
        let area = RadharcIPC.Area(x: Int32(t.area.x), y: Int32(t.area.y), width: Int32(t.area.width),
                                   height: Int32(t.area.height))
        guard let frames = try? c.client.arrange(area: area, windows: t.windows, focused: t.focused, params: t.params),
          frames.count == t.windows.count
        else {
          gone(c, state, &conns)
          continue
        }
        state.lock.withLock {
          let effects = state.scene.applyTiles(n, zip(t.windows, frames).map { (id: $0, frame: rect($1)) })
          state.apply(effects)
          if state.desk.switchAt != nil { state.desk.switchIn = true }
          state.noteChanges()
          state.wake()
        }
      case .act(let n, let verb):
        guard let t = state.lock.withLock({ state.scene.tiling(n) }),
          let c = conns.first(where: { same($0.name, t.layout) })
        else { continue }
        do throws(IPCError<RadharcIPC.WindowError>) {
          let change = try c.client.act(verb: verb, windows: t.windows, focused: t.focused, params: t.params)
          state.lock.withLock {
            state.apply(state.scene.setLayoutChange(n, order: change.order, focused: change.focused, params: change.params))
            state.desk.ask(.store(area: "Workspaces", name: "Workspaces:\(n):Params", value: .string(change.params)))
            state.noteChanges()
            state.wake()
          }
        } catch .remote {
          state.lock.withLock { state.desk.refused += 1 }
        } catch {
          gone(c, state, &conns)
        }
      case .store(let area, let name, let value):
        if !Settings.store(area, name, value, ns) { print("radharc: can't keep \(name)") }
        state.lock.withLock { state.desk.writes.finished(area) }
      case .serve(let a):
        a.serve(a.raw, a.recorded)
      case .theme:
        // A write to Appearance or Workspaces queued or running would make what
        // is read now stale; its watch event asks again.
        let pending = state.lock.withLock { state.desk.writes.holds(["Appearance", "Workspaces"]) }
        if !pending { settleTheme(state, ns) }
      }
    }
  }
}

/// A layout that failed or was late: dropped; its workspaces keep their
/// frames until one registers under its name again.
func gone(_ c: LayoutConn, _ state: State, _ conns: inout [LayoutConn]) {
  print("radharc: layout \(c.name) is gone")
  conns.removeAll { $0 === c }
  let names = conns.map { $0.name }
  state.lock.withLock {
    state.desk.layouts = names
    state.desk.failed += 1
  }
}

/// A layout registering (`layout`): its channel goes to the worker.
struct LayoutProviderSession: RadharcIPC.LayoutProviderHandler {
  let state: State
  func register(layout: consuming Handle) {
    let raw = layout.release()
    state.lock.withLock { state.desk.ask(.register(raw)) }
  }
}

// MARK: The verbs

/// A workspace number from a word: 1 to the count.
func workspaceNumber(_ w: Substring.UTF8View?, _ state: State) -> Int? {
  guard let w, !w.isEmpty, w.count <= 2, w.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
  let n = w.reduce(0) { $0 * 10 + Int($1 - 0x30) }
  return n >= 1 && n <= state.scene.spaces.count ? n : nil
}

/// Workspace `n`'s mode set, kept, and timed (desktop.mode_switch). Under
/// the lock.
func setMode(_ n: Int, _ mode: RadharcIPC.WorkspaceMode, _ state: State) -> Bool {
  guard let effects = state.scene.setMode(n, mode) else { return false }
  guard !effects.isEmpty else { return true }
  if n == state.scene.current {
    state.desk.switchAt = state.latches
    state.desk.switchIn = mode == .space
  }
  state.apply(effects)
  state.desk.ask(.store(area: "Workspaces", name: "Workspaces:\(n):Mode", value: .string(mode == .tile ? "tile" : "space")))
  return true
}

/// `ctl`'s words: `workspace N`, `send N [ID]`, `mode tile|space|toggle
/// [N]`, `layout NAME [N]`, `act VERB...`. Whether they were understood
/// and done. Under the lock.
func deskVerb(_ text: String, _ state: State) -> Bool {
  let words = text.utf8.split(whereSeparator: { $0 == 0x20 || $0 == 0x0A || $0 == 0x09 })
  guard let verb = words.first.map({ String(decoding: $0, as: UTF8.self) }) else { return false }
  let scene = state.scene
  var done = true
  switch verb {
  case _ where same(verb, "theme"):
    // A workspace's own theme (D119), or `none`: Appearance's.
    guard words.count == 2 || words.count == 3 else { return false }
    let n = words.count == 3 ? workspaceNumber(words[2], state) : scene.current
    let name = String(decoding: words[1], as: UTF8.self)
    guard let n, same(name, "none") || state.desk.themes?.installed(name) == true else { return false }
    state.desk.ask(.store(area: "Workspaces", name: "Workspaces:\(n):Theme", value: .string(same(name, "none") ? "" : name)))
    state.desk.ask(.theme)
  case _ where same(verb, "scale"):
    // The UI scale (D203): `scale PERCENT` (100 to 300) or `scale auto` for every output, `scale ID PERCENT` or
    // `scale ID auto` for one output, as `status` numbers them; kept in Settings, which sets it in force.
    guard words.count == 2 || words.count == 3, let p = UIScale.percent(word: String(decoding: words[words.count - 1], as: UTF8.self))
    else { return false }
    if words.count == 3 {
      guard words[1].count <= 9, words[1].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return false }
      let id = UInt32(words[1].reduce(0) { $0 * 10 + Int($1 - 0x30) })
      guard state.setScale(percent: p, output: id) else { return false }
      state.desk.ask(.store(area: "Outputs", name: "Outputs:\(id):Scale", value: .int(Int64(p))))
    } else {
      _ = state.setScale(percent: p)
      state.desk.ask(.store(area: "Appearance", name: Settings.scale.name, value: .string(p == 0 ? "automatic" : String(p))))
    }
  case _ where same(verb, "meter"):
    // The frame-rate meter (D211): `meter on|off` for the focused window, `meter on|off ID` for one by its number, or
    // `meter on|off TITLE...` for the first window whose title holds the words, case ignored.
    guard words.count >= 2 else { return false }
    let on = same(String(decoding: words[1], as: UTF8.self), "on")
    guard on || same(String(decoding: words[1], as: UTF8.self), "off") else { return false }
    var id = scene.focused
    if words.count >= 3 {
      var wanted: [UInt8] = []
      for (i, w) in words.dropFirst(2).enumerated() {
        if i > 0 { wanted.append(0x20) }
        for b in w { wanted.append(b >= 0x41 && b <= 0x5A ? b + 32 : b) }
      }
      if wanted.count <= 9, wanted.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
        id = UInt32(wanted.reduce(0) { $0 * 10 + Int($1 - 0x30) })
      } else {
        id = 0
        search: for w in scene.windows {
          let title = w.title.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
          guard title.count >= wanted.count else { continue }
          var i = 0
          while i + wanted.count <= title.count {
            if title[i..<(i + wanted.count)].elementsEqual(wanted) {
              id = w.id
              break search
            }
            i += 1
          }
        }
      }
    }
    guard id != 0, let ws = state.window(id) else { return false }
    state.setMeter(ws, on: on, now: Clock.monotonic())
  case _ where same(verb, "lock"):
    // The lock screen (D118): refused if nothing could unlock it.
    guard words.count == 1 else { return false }
    done = state.lockScreen(now: Clock.monotonic())
  case _ where same(verb, "workspace"):
    guard words.count == 2, let n = workspaceNumber(words[1], state), let e = scene.switchTo(n) else { return false }
    state.apply(e)
  case _ where same(verb, "send"):
    guard words.count == 2 || words.count == 3, let n = workspaceNumber(words[1], state) else { return false }
    var id = scene.focused
    if words.count == 3 {
      guard words[2].count <= 9, words[2].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return false }
      id = UInt32(words[2].reduce(0) { $0 * 10 + Int($1 - 0x30) })
    }
    guard let e = scene.send(id, to: n) else { return false }
    state.apply(e)
  case _ where same(verb, "mode"):
    guard words.count == 2 || words.count == 3 else { return false }
    let n = words.count == 3 ? workspaceNumber(words[2], state) : scene.current
    guard let n else { return false }
    let word = String(decoding: words[1], as: UTF8.self)
    let mode: RadharcIPC.WorkspaceMode
    if same(word, "tile") {
      mode = .tile
    } else if same(word, "space") {
      mode = .space
    } else if same(word, "toggle") {
      mode = scene.spaces[n - 1].mode == .tile ? .space : .tile
    } else {
      return false
    }
    done = setMode(n, mode, state)
  case _ where same(verb, "layout"):
    guard words.count == 2 || words.count == 3 else { return false }
    let n = words.count == 3 ? workspaceNumber(words[2], state) : scene.current
    let name = String(decoding: words[1], as: UTF8.self)
    guard let n, let e = scene.setLayout(n, name) else { return false }
    state.apply(e)
    state.desk.ask(.store(area: "Workspaces", name: "Workspaces:\(n):Layout", value: .string(name)))
  case _ where same(verb, "act"):
    guard words.count >= 2, scene.spaces[scene.current - 1].mode == .tile else { return false }
    let rest = words.dropFirst().map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ")
    state.desk.ask(.act(scene.current, rest))
  default:
    return false
  }
  state.noteChanges()
  state.wake()
  return done
}

/// The `workspaces` file: a line each, `N MODE LAYOUT current|- WINDOWS
/// PARAMS`.
func workspacesText(_ state: State) -> String {
  state.scene.spaces.enumerated().map { (i, s) in
    let n = i + 1
    let count = state.scene.windows.filter { $0.workspace == n && $0.popupOf == nil }.count
    return "\(n) \(s.mode == .tile ? "tile" : "space") \(s.layout) \(n == state.scene.current ? "current" : "-") \(count)"
      + (s.params.isEmpty ? "" : " " + s.params) + "\n"
  }.joined()
}

/// The workspaces kept in Settings (D116), before any window opens.
func restoreWorkspaces(_ state: State, _ ns: Namespace) {
  let kept = Settings.read("Workspaces", ns)
  func string(_ name: String) -> String? {
    guard case .string(let s)? = kept.first(where: { same($0.name, name) })?.value else { return nil }
    return s
  }
  if case .int(let n)? = kept.first(where: { same($0.name, "Workspaces:Count") })?.value {
    state.scene.setWorkspaceCount(Int(n))
  }
  for n in 1...state.scene.spaces.count {
    let mode: RadharcIPC.WorkspaceMode = string("Workspaces:\(n):Mode").map { same($0, "tile") } == true ? .tile : .space
    state.scene.restoreWorkspace(n, mode: mode, layout: string("Workspaces:\(n):Layout") ?? "",
                                 params: string("Workspaces:\(n):Params") ?? "")
  }
}

// MARK: Themes (D119)

/// The theme in force from Settings, off the lock: the shown workspace's
/// (`Workspaces:<n>:Theme`), else `Appearance:Theme`; with
/// `Appearance:HighContrast` and `Appearance:Accent`'s knob. With no
/// volume, the theme stays as `ctl` left it.
func settleTheme(_ state: State, _ ns: Namespace) {
  guard let themes = state.desk.themes, (try? ns.open("/data")) != nil else { return }
  let n = state.lock.withLock { state.scene.current }
  let app = Settings.read("Appearance", ns), spaces = Settings.read("Workspaces", ns)
  func string(_ kept: [(name: String, value: SettingValue)], _ name: String) -> String? {
    guard case .string(let s)? = kept.first(where: { same($0.name, name) })?.value, !s.isEmpty else { return nil }
    return s
  }
  let theme = string(spaces, "Workspaces:\(n):Theme") ?? string(app, Settings.theme.name) ?? "platinum-indigo"
  var contrast = false
  if case .bool(true)? = app.first(where: { same($0.name, Settings.highContrast.name) })?.value { contrast = true }
  let accent = string(app, Settings.accent.name) ?? "theme"
  themes.settle(theme: theme, highContrast: contrast, knobs: same(accent, "theme") ? [] : [("accent", "accent." + accent)])
}

// MARK: UI scale (D203)

/// The UI scale from Settings, off the lock: `Appearance:Scale` for every output, and any output's own
/// `Outputs:<id>:Scale`. With no volume, the scales stay as `ctl` left them.
func settleScale(_ state: State, _ ns: Namespace) {
  guard (try? ns.open("/data")) != nil else { return }
  let areas = ["Appearance", "Outputs"]
  // What is read while a write to these areas is pending, or across one, is older than the write: the write's own
  // watch event settles again.
  let readAt = state.lock.withLock { () -> Int? in
    state.desk.writes.holds(areas) ? nil : state.desk.writes.generation
  }
  guard let readAt else { return }
  var everywhere = 0
  if case .string(let s) = Settings.value(Settings.scale, ns), let p = UIScale.percent(word: s) { everywhere = p }
  var own: [(id: UInt32, percent: Int)] = []
  for (name, value) in Settings.read("Outputs", ns) {
    // `Outputs:<id>:Scale`.
    let parts = name.utf8.split(separator: 0x3A)
    guard parts.count == 3, same(String(decoding: parts[2], as: UTF8.self), "Scale"), case .int(let p) = value,
      p >= 100 && p <= 300, parts[1].count <= 9, parts[1].allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
    else { continue }
    own.append((UInt32(parts[1].reduce(0) { $0 * 10 + Int($1 - 0x30) }), Int(p)))
  }
  state.lock.withLock {
    guard state.desk.writes.allows(readAt: readAt, of: areas) else { return }
    let unchanged = own.count == state.scaleOf.count && own.allSatisfy { o in state.ownScale(o.id) == o.percent }
    guard everywhere != state.scaleEverywhere || !unchanged else { return }
    state.scaleEverywhere = everywhere
    state.scaleOf = own
    state.refreshOutputs()
  }
}

// MARK: The lock screen (D118)

/// `Lock:Minutes` (10 if unset; 0 never), and `Lock:Locked`: a lock that
/// outlives Radharc's restart. Under the lock.
func restoreLock(_ state: State, _ ns: Namespace) {
  let kept = Settings.read("Lock", ns)
  state.lockAfter = lockMinutes(kept) * 60_000_000_000
  if case .bool(true)? = kept.first(where: { same($0.name, "Lock:Locked") })?.value {
    state.scene.setLocked(true, now: Clock.monotonic())
  }
}

func lockMinutes(_ kept: [(name: String, value: SettingValue)]) -> Int64 {
  guard case .int(let m)? = kept.first(where: { same($0.name, "Lock:Minutes") })?.value, m >= 0 else { return 10 }
  return Int64(m)
}

// MARK: Spatial memory

/// An app's window closing: its spatial frame kept in `Frames` (`APP` =
/// `WORKSPACE X Y W H`: the place in device pixels, the size in logical ones, D203), for the app's next window. Under the lock.
func keepFrame(_ w: SceneWindow, _ state: State) {
  guard !w.app.isEmpty, !w.isView, w.popupOf == nil, !w.desktop, !w.panel, w.workspace > 0 else { return }
  let f = w.spatial ?? (w.fullscreen ? nil : w.content)
  guard let f else { return }
  state.desk.ask(.store(area: "Frames", name: "Frames:" + w.app,
                        value: .string("\(w.workspace) \(f.x) \(f.y) \(UIScale.logical(f.width, w.scale)) \(UIScale.logical(f.height, w.scale))")))
}

/// An app's frame as kept, if any: read off the lock.
func keptFrame(_ app: String, _ ns: Namespace) -> (workspace: Int, frame: Radharc.Rect)? {
  guard case .string(let s)? = Settings.read("Frames", ns).first(where: { same($0.name, "Frames:" + app) })?.value
  else { return nil }
  var v: [Int] = []
  for w in s.utf8.split(separator: 0x20) {
    var neg = false, n = 0, digits = 0
    for b in w {
      if b == 0x2D && digits == 0 && !neg { neg = true; continue }
      guard b >= 0x30 && b <= 0x39, digits < 6 else { return nil }
      n = n * 10 + Int(b - 0x30)
      digits += 1
    }
    guard digits > 0 else { return nil }
    v.append(neg ? -n : n)
  }
  guard v.count == 5, v[3] >= 16, v[4] >= 16 else { return nil }
  return (v[0], Radharc.Rect(x: v[1], y: v[2], width: v[3], height: v[4]))
}

/// Window `id` of `app` opening where the app's last window was, if it's
/// the app's only one and hasn't placed itself: on its workspace, at its
/// frame. Under the lock.
func placeAtKept(_ id: UInt32, _ app: String, _ kept: (workspace: Int, frame: Radharc.Rect), _ state: State) {
  let scene = state.scene
  guard let w = scene.window(id), !w.placed, !w.undecorated,
    !scene.windows.contains(where: { $0.id != id && same($0.app, app) && !$0.isView && $0.popupOf == nil })
  else { return }
  var effects: [SceneEffect] = []
  if kept.workspace != w.workspace, let e = scene.send(id, to: kept.workspace) { effects += e }
  let f = kept.frame
  let x = min(max(f.x, 0), scene.width - 32), y = min(max(f.y, w.tabHeight), scene.height - 32)
  let size = (width: UIScale.device(f.width, w.scale), height: UIScale.device(f.height, w.scale))
  effects += scene.move(id, x: x, y: y) ?? []
  if size.width != w.content.width || size.height != w.content.height {
    effects += scene.resize(id, width: min(size.width, scene.width), height: min(size.height, scene.height)) ?? []
  }
  state.apply(effects)
}

// MARK: shortcuts

struct ShortcutsSession: RadharcIPC.ShortcutsHandler {
  let state: State
  let key: UInt64
  let end: OnGone
  func register(_ chord: RadharcIPC.Chord) throws(RadharcIPC.WindowError) -> UInt32 {
    let id = state.lock.withLock { () -> UInt32? in
      guard !state.desk.chords.contains(where: { $0.chord == chord }) else { return nil }
      state.desk.nextChord += 1
      state.desk.chords.append((state.desk.nextChord, chord, key))
      return state.desk.nextChord
    }
    guard let id else { throw .invalid }
    return id
  }
  func unregister(_ id: UInt32) {
    state.lock.withLock { state.desk.chords.removeAll { $0.id == id && $0.holder == key } }
  }
  func heard(events: UInt32) {
    state.lock.withLock {
      guard let i = state.desk.holders.firstIndex(where: { $0.key == key }) else { return }
      state.desk.holders[i].flow.heard(events)
      if state.desk.holders[i].server != 0 { state.dispatcher.wake(state.desk.holders[i].server) }
    }
  }
}

/// Serves `shortcuts` on the capability `raw` for `client` (off the lock). Not served yet: the capability closes.
func serveShortcuts(_ raw: UInt64, _ client: String, recorded: Bool, _ state: State) {
  _ = Handle(raw: raw)
}

/// A key matched against the chords held, before focus: a chord's holder
/// hears it, and nothing else does, its key-up and repeats included.
/// Whether the key was taken. Under the lock.
func chordTaken(_ e: InputEvent, _ state: State) -> Bool {
  let desk = state.desk
  let held = e.modifiers & ~InputEvent.Modifier.capsLock
  if e.kind == .keyDown, e.flags & InputEvent.isRepeat == 0,
    let c = desk.chords.first(where: { $0.chord.code == e.code && $0.chord.modifiers == held }),
    let k = desk.holders.firstIndex(where: { $0.key == c.holder })
  {
    // One a chord for a holder that is behind.
    if !desk.holders[k].flow.behind || !desk.holders[k].pressed.contains(c.id) { desk.holders[k].pressed.append(c.id) }
    desk.chordsPressed += 1
    if desk.holders[k].server != 0 { state.dispatcher.wake(desk.holders[k].server) }
    desk.consumed.append(e.code)
    return true
  }
  if e.kind == .keyUp, let i = desk.consumed.firstIndex(of: e.code) {
    desk.consumed.remove(at: i)
    return true
  }
  return e.kind == .keyDown && desk.consumed.contains(e.code)  // its repeats
}

/// A gated service at `service` in `client`'s tree: served if the user
/// allowed it (recorded, or this session), refused if they recorded no,
/// else asked on the prompt with the channel held.
func gated(_ tree: NodeTree, _ service: String, client: String, _ ns: Namespace, _ state: State,
           _ serve: @escaping (UInt64, Bool) -> Void)
{
  tree.service(service) { (channel: consuming Handle) throws(Status) in
    let raw = channel.release()
    let kept = Grants.recorded(client, service, ns)
    if kept == true { return serve(raw, true) }
    if kept == false {
      _ = Handle(raw: raw)
      print("radharc: \(client) was refused \(service)")
      return
    }
    let now = state.lock.withLock { () -> Bool in
      if state.desk.allowed(client, service) { return true }
      let entry = "ask=confirm \(rcPair("app", client)) service=\(service) answers=session,always\n"
      guard let q = try? PromptQuestion(parsing: Array(entry.utf8), id: state.scene.newPromptID(), asker: "radharc") else {
        _ = Handle(raw: raw)
        return false
      }
      state.desk.asking.append(GatedAsk(id: q.id, client: client, service: service, raw: raw, serve: serve))
      state.asked += 1
      state.scene.ask(q, now: Clock.monotonic())
      return false
    }
    if now { serve(raw, false) } else { state.wake() }
  }
}

/// Follows Grants (Settings' watch): a recorded grant revoked, or changed
/// to no, closes the channels it opened.
func followGrants(_ state: State, _ ns: Namespace, _ kit: KeyboardKit) {
  guard var watch = Settings.watch(ns) else {
    print("radharc: no /data/Settings: grants revoked close nothing until restart")
    return
  }
  while let e = try? watch.nextEvent() {
    guard case .changed(let c) = e else { continue }
    if Settings.touches(c, "Appearance") || Settings.touches(c, "Workspaces") {
      state.lock.withLock { state.desk.ask(.theme) }
    }
    if Settings.touches(c, "Appearance") || Settings.touches(c, "Outputs") { settleScale(state, ns) }
    if Settings.touches(c, "Keyboard") { kit.apply(state, ns) }
    if Settings.touches(c, "Lock") {
      let after = lockMinutes(Settings.read("Lock", ns)) * 60_000_000_000
      state.lock.withLock { state.lockAfter = after }
      state.wake()
    }
    guard Settings.touches(c, Grants.area) else { continue }
    let held = state.lock.withLock { state.desk.holders.filter { $0.recorded && $0.server != 0 }.map { ($0.server, $0.client) } }
    for (server, client) in held where Grants.recorded(client, "shortcuts", ns) != true {
      print("radharc: \(client)'s shortcuts revoked")
      state.dispatcher.unwatch(server)
    }
    let captors = state.lock.withLock { state.desk.captors.filter { $0.recorded && $0.server != 0 }.map { ($0.server, $0.client) } }
    for (server, client) in captors where Grants.recorded(client, "capture", ns) != true {
      print("radharc: \(client)'s capture revoked")
      state.dispatcher.unwatch(server)
    }
  }
}

// MARK: The keyboard: repeat and layout (radharc(4))

/// What Radharc does with kbdfs's keys besides routing them: repeats the
/// key held (KeyRepeat), by Settings' delay and rate, and follows the
/// layout Settings chose into kbdfs and into its own decoding of /dev/kbd.
final class KeyboardKit: @unchecked Sendable {
  /// Under the state's lock.
  var repeating = KeyRepeat()
  /// The layout kbdfs is on, as Radharc last set it.
  var layout = "us"
  /// The repeats made since it started.
  var sent = 0
  /// Rung when the repeat's deadline changes: a key went down or came up.
  let bell: Counter
  /// /dev/kbd's decoder, which a new layout's keymap moves.
  let decoder = Locked(KeyboardDecoder())
  /// kbdfs's keyboard, in this process: the input thread feeds it keys, and a layout change swaps its map under `keyLock`.
  let keyboard = Keyboard()
  let keyLock = Locked(0)

  init() throws(Status) { bell = try Counter.create() }

  /// A key event, given to `window` (0: to none, the prompt or the lock or no window having taken it): a press
  /// starts or moves the repeat, in that window, and one nobody got ends it; a release ends it. Under the
  /// state's lock.
  func noted(_ e: InputEvent, window: UInt32) {
    var changed = false
    if e.kind == .keyDown, e.flags & InputEvent.isRepeat == 0, window == 0 {
      changed = repeating.cancel()
    } else {
      changed = repeating.note(e, now: Clock.monotonic())
      if e.kind == .keyDown, repeating.deadline != nil { repeating.window = window }
    }
    if changed { try? bell.add(1) }
  }

  /// Whether a repeat due now may go on: the key's window still has the focus, and no prompt or lock has the
  /// keys. If not it ends. Under the state's lock.
  func mayRepeat(_ state: State) -> Bool {
    let scene = state.scene
    return repeating.permits(focused: scene.focused, taken: scene.prompts.showing != nil || scene.locked)
  }

  /// Settings' keyboard: the repeat's delay and rate, now, and the layout,
  /// written to kbdfs's `layout` and its keymap read back for the decoder.
  func apply(_ state: State, _ ns: Namespace) {
    let delay = Settings.value(Settings.repeatDelay, ns).int ?? 500
    let rate = Settings.value(Settings.repeatRate, ns).int ?? 30
    state.lock.withLock { repeating.set(delayMs: Int(delay), rate: Int(rate)) }
    let name = Settings.value(Settings.layout, ns).string ?? "us"
    guard !same(name, layout) else { return }
    let map: Keymap = keyLock.withLock { _ in
      guard keyboard.setLayout(name) else { return Keymap.us }
      return keyboard.map
    }
    guard same(keyboard.layout, name) else {
      print("radharc: keyboard: kbdfs won't take the layout '\(name)'")
      return
    }
    decoder.withLock { $0.use(map) }
    state.lock.withLock { layout = name }
    print("radharc: keyboard: layout \(name)")
  }

  /// `status`'s line.
  var summary: String {
    "keyboard \(layout) repeat \(repeating.delay / 1_000_000) ms \(1_000_000_000 / repeating.interval) a second sent \(sent)\n"
  }
}

/// The repeat thread: asleep while no key is held, so an idle desktop has
/// no wakeup from it; with one held, awake at each repeat due.
func runRepeat(_ state: State, _ kit: KeyboardKit) {
  while true {
    let seen = kit.bell.read()
    let due = state.lock.withLock { kit.repeating.deadline }
    do throws(Status) {
      try kit.bell.wait(until: seen + 1, deadline: due ?? 0)
      continue  // a key went down or came up: its deadline again
    } catch {
      guard error == .timedOut else {
        print("radharc: keyboard: the repeat thread stopped: \(error.rawValue)")
        return
      }
    }
    state.lock.withLock {
      guard kit.mayRepeat(state) else { return }
      for e in kit.repeating.take(now: Clock.monotonic()) {
        route(e, state)
        kit.sent += 1
      }
    }
  }
}
