// SPDX-License-Identifier: BSD-3-Clause

// tracker: the files in windows (tracker(4)), a Kit app over KitPlatform: the data volume's root as a folder window and a window for each
// other folder or query opened from it, each fed by a thread that waits on its watch or live query. The plumber's ports `folder` and `find`
// (/svc/plumber) open a folder's window and a new query window; a document opened is routed to the plumber by its type. With `test` as its
// argument it seeds a folder and sends the plumber the messages Deskbar's Find and Recent send, saying what came of each.

import Fs
import IPC
import Kit
import KitPlatform
import Node
import Settings
import Sys
import Tracker
import TrackerApp

/// The plumber's message in plumb(6)'s form (src, dst, wdir, type, attr, ndata: a line each; then the data).
func packed(src: String, wdir: String, type: String, data: String) -> String {
  "\(src)\n\n\(wdir)\n\(type)\n\n\(data.utf8.count)\n\(data)"
}

/// A message's type and data, or nil if the bytes aren't six lines and as much data as the last says.
func parsed(_ bytes: [UInt8]) -> (type: String, data: String)? {
  var lines: [Int] = []
  var i = 0
  while i < bytes.count && lines.count < 6 {
    if bytes[i] == 0x0A { lines.append(i) }
    i += 1
  }
  guard lines.count == 6 else { return nil }
  let type = String(decoding: bytes[(lines[2] + 1)..<lines[3]], as: UTF8.self)
  return (type, String(decoding: bytes[(lines[5] + 1)...], as: UTF8.self))
}

/// A path in the data volume from the plumber's: "/data" is the root; nil for one that isn't under it.
func volumePath(_ p: String) -> String? {
  let b = Array(p.utf8)
  let prefix = Array("/data".utf8)
  guard b.count >= prefix.count, Array(b[0..<prefix.count]) == prefix else { return nil }
  if b.count == prefix.count { return "" }
  guard b[prefix.count] == UInt8(ascii: "/") else { return nil }
  return String(decoding: b[(prefix.count + 1)...], as: UTF8.self)
}

/// Whether `text` holds `word`, byte for byte.
func has(_ text: String, _ word: String) -> Bool {
  let t = Array(text.utf8), w = Array(word.utf8)
  if w.isEmpty || t.count < w.count { return false }
  var i = 0
  while i + w.count <= t.count {
    if Array(t[i..<(i + w.count)]) == w { return true }
    i += 1
  }
  return false
}

func absolute(_ path: String) -> String { path.isEmpty ? "/data" : "/data/" + path }

func volume(_ ns: Namespace) throws -> Volume {
  let cap = try ns.connect("/data")
  return Volume(root: try FsIPC.DirectoryClient(connect: cap))
}

func say(_ line: String) { Log.write("athanor: tracker: " + line + "\n") }

/// A value handed to one thread, which then owns it.
final class Handed<T>: @unchecked Sendable {
  var value: T?
  init(_ v: T) { value = v }
  func take() -> T? {
    defer { value = nil }
    return value
  }
}

/// A query's name pattern: the text of `name == "PATTERN"` (the only query Athanor's volume service can't run itself: it answers none), or nil.
func namePattern(_ text: String) -> [UInt8]? {
  let b = Array(text.utf8)
  let head = Array("name == \"".utf8)
  guard b.count > head.count + 0, Array(b[0..<head.count]) == head, b[b.count - 1] == UInt8(ascii: "\"") else { return nil }
  let body = Array(b[head.count..<(b.count - 1)])
  return body.contains(UInt8(ascii: "\"")) ? nil : body
}

/// Whether `name` matches a glob of `*` (any run) and `?` (one byte).
func glob(_ p: [UInt8], _ n: [UInt8]) -> Bool {
  var pi = 0, ni = 0, star = -1, mark = 0
  while ni < n.count {
    if pi < p.count, p[pi] == UInt8(ascii: "*") {
      star = pi
      mark = ni
      pi += 1
    } else if pi < p.count, p[pi] == UInt8(ascii: "?") || p[pi] == n[ni] {
      pi += 1
      ni += 1
    } else if star >= 0 {
      pi = star + 1
      mark += 1
      ni = mark
    } else {
      return false
    }
  }
  while pi < p.count, p[pi] == UInt8(ascii: "*") { pi += 1 }
  return pi == p.count
}

/// What runs a query window's text where the volume can't: a thread that walks the tree for the names that match, each run's matches then `current`
/// (the window's `Feed` would ask the volume to run it live).
final class Search: @unchecked Sendable {
  let stopping = Locked<Bool>(false)
  let wanted = Locked<(text: String, generation: UInt64)?>(nil)

  func stop() { stopping.withLock { $0 = true } }
  func run(_ text: String, generation: UInt64) { wanted.withLock { $0 = (text, generation) } }

  static func start(volume: Volume, window: QueryWindow, wake: @escaping @Sendable () -> Void) throws(Status) -> Search {
    let search = Search()
    let handed = Handed(volume)
    _ = try Thread.spawn {
      guard let v = handed.take() else { return }
      var done: UInt64 = 0
      while !search.stopping.withLock({ $0 }) {
        guard let w = search.wanted.withLock({ $0 }), w.generation != done else {
          sleep(until: Clock.monotonic() + 100_000_000)
          continue
        }
        done = w.generation
        guard let pattern = namePattern(w.text) else {
          window.failed(.badQuery, generation: done)
          wake()
          continue
        }
        search.scan(v, pattern, window, done, wake)
      }
    }
    return search
  }

  func scan(_ v: Volume, _ pattern: [UInt8], _ window: QueryWindow, _ generation: UInt64, _ wake: @Sendable () -> Void) {
    var folders = [""]
    var seq: UInt64 = 0
    var seen = 0
    while let folder = folders.popLast(), seen < 100_000 {
      if stopping.withLock({ $0 }) || wanted.withLock({ $0 })?.generation != generation { return }
      guard let entries = try? v.entries(folder) else { continue }
      var changes: [FsIPC.QueryChange] = []
      for e in entries {
        let path = folder.isEmpty ? e.name : folder + "/" + e.name
        seen += 1
        if glob(pattern, Array(e.name.utf8)) {
          seq += 1
          changes.append(FsIPC.QueryChange(kind: .added, node: e.node, path: "/" + path, seq: seq))
        }
        if e.isDirectory { folders.append(path) }
      }
      if !changes.isEmpty {
        window.deliver(changes, generation: generation)
        wake()
      }
    }
    window.deliver([FsIPC.QueryChange(kind: .current, node: 0, path: "", seq: seq)], generation: generation)
    wake()
  }
}

/// What the test asks of the plumber, in order.
enum Phase { case find, waitFind, folder, waitFolder, document, done }

final class Host: TrackerHost {
  let ns: Namespace
  let session: Session
  var folders: [(path: String, window: KitWindow, app: FolderWindow, feed: Feed)] = []
  var queries: [(path: String, window: KitWindow, app: QueryWindow, feed: Search)] = []
  var phase = Phase.done
  var said: [String] = []

  init(ns: Namespace, session: Session) {
    self.ns = ns
    self.session = session
  }

  /// A window's place: cascaded by the windows open.
  func frame(_ state: FolderState, query: Bool) -> (x: Int32, y: Int32, width: Int32, height: Int32) {
    if let f = state.frame, f.width >= 64, f.height >= 64 { return f }
    let n = Int32(folders.count + queries.count)
    return (40 + 24 * n, 40 + 24 * n, query ? 720 : 640, query ? 400 : 420)
  }

  func open(folder path: String) {
    var i = 0
    while i < folders.count {
      if folders[i].path.utf8.elementsEqual(path.utf8) { return }
      i += 1
    }
    guard let v = try? volume(ns), let fv = try? volume(ns), let app = try? FolderWindow(path: path, volume: v, host: self) else {
      say("can't open \(path)")
      return
    }
    let f = frame(app.state, query: false)
    guard let w = try? session.open(ns, app, width: f.width, height: f.height, at: (f.x, f.y)),
      let feed = try? Feed.folder(path, volume: fv, window: app, wake: session.waker)
    else {
      say("can't show \(path)")
      return
    }
    w.onCloseRequested = { self.close(app) }
    w.onMoved = { x, y in app.moved(x: x, y: y) }
    folders.append((path, w, app, feed))
    Recent.note(Recent.folders, absolute(path), ns)
  }

  func open(query path: String) {
    var i = 0
    while i < queries.count {
      if queries[i].path.utf8.elementsEqual(path.utf8) { return }
      i += 1
    }
    guard let v = try? volume(ns), let fv = try? volume(ns),
      let app = try? QueryWindow(path: path, volume: v, host: self, clock: { Clock.monotonic() })
    else {
      say("can't open \(path)")
      return
    }
    let f = frame(app.state, query: true)
    guard let w = try? session.open(ns, app, width: f.width, height: f.height, at: (f.x, f.y)),
      let feed = try? Search.start(volume: fv, window: app, wake: session.waker)
    else {
      say("can't show \(path)")
      return
    }
    w.onCloseRequested = { self.close(app) }
    w.onMoved = { x, y in app.moved(x: x, y: y) }
    queries.append((path, w, app, feed))
    feed.run(app.text, generation: app.generation)
  }

  func run(_ query: QueryWindow) {
    var i = 0
    while i < queries.count {
      if queries[i].app === query { queries[i].feed.run(query.text, generation: query.generation) }
      i += 1
    }
  }

  func close(_ window: any App) {
    var i = 0
    while i < folders.count {
      if folders[i].app === window {
        let f = folders.remove(at: i)
        f.feed.stop()
        session.close(f.window)
        return
      }
      i += 1
    }
    i = 0
    while i < queries.count {
      if queries[i].app === window {
        let q = queries.remove(at: i)
        q.feed.stop()
        session.close(q.window)
        return
      }
      i += 1
    }
  }

  func quit() {}

  /// A document opened: its message to the plumber, which picks the port by its rules.
  func route(_ path: String, type: String) -> String? {
    let folder = Path.split(path).folder
    let text = packed(src: "tracker", wdir: absolute(folder), type: type, data: absolute(path))
    guard ns.writeText("/svc/plumber/send", text) else { return "Nothing opens \(type)" }
    if type != "text" { Recent.note(Recent.documents, type + "\t" + absolute(path), ns) }
    return nil
  }

  func addOns() -> [AddOn] { [] }
  func run(addOn service: String, paths: [String]) -> String? { "no add-ons" }

  /// Find: a query window over the volume, its query file kept in /Queries (Be's Find). A name search live over the tree.
  static let queriesFolder = "Queries"
  func find() {
    guard let v = try? volume(ns) else { say("find: no volume"); return }
    if (try? v.stat(Host.queriesFolder)) == nil { _ = try? v.makeFolder(in: "", named: Host.queriesFolder) }
    guard let q = try? v.makeQuery(in: Host.queriesFolder, named: "Find", text: "name == \"*\"") else { say("find: no query file"); return }
    say("find: \(q)")
    open(query: q)
  }

  /// A message the plumber sent to a port Tracker listens on.
  func routed(find isFind: Bool, _ bytes: [UInt8]) {
    say("routed \(isFind ? "find" : "folder"), \(bytes.count) bytes")
    guard let m = parsed(bytes) else { return }
    if isFind {
      find()
    } else if let path = volumePath(m.data) {
      open(folder: path)
    }
  }

  // The test's side: what Deskbar's Find and a Recent folder send, and what came of each.

  func send(type: String, data: String) -> Bool {
    ns.writeText("/svc/plumber/send", packed(src: "deskbar", wdir: "/", type: type, data: data))
  }

  func once(_ line: String) -> Bool {
    for s in said where s.utf8.elementsEqual(line.utf8) { return false }
    said.append(line)
    say(line)
    return true
  }

  /// Sends the message a phase waits to have taken (the plumber refuses until the ports' readers are registered).
  func advance() {
    switch phase {
    case .find: if send(type: "tracker/find", data: "find") { phase = .waitFind }
    case .folder: if send(type: "text", data: "/data/home") { phase = .waitFolder }
    case .document: openDocument()
    default: break
    }
  }

  func afterFrame() {
    if phase == .waitFind {
      for q in queries where q.app.results.current && q.path.utf8.starts(with: Host.queriesFolder.utf8) {
        let n = q.app.results.folder.entries.count
        if once("find window \(queries.count) results \(n)") { phase = .folder; advance() }
      }
    }
    guard phase == .waitFolder else { return }
    for f in folders where f.app.loaded && f.path.utf8.elementsEqual("home".utf8) {
      let n = f.app.folder.entries.count
      if once("opened folder \(f.path), \(n) entries") {
        let recent = Recent.list(Recent.folders, ns)
        _ = once("recent folders \(recent.count) first \(recent.first ?? "")")
        phase = .document
      }
    }
  }

  /// A document opened in the `home` folder's window, as a double-click opens it: the plumber sends it to its type's port. Tried again until the
  /// plumber takes it (the port's reader may not have opened it yet).
  func openDocument() {
    for f in folders where f.app.loaded && f.path.utf8.elementsEqual("home".utf8) {
      for e in f.app.folder.entries where e.name.utf8.elementsEqual("a.md".utf8) {
        f.app.open(e)
        if f.app.message == nil {
          say("routed document home/\(e.name), \(e.type ?? "no type")")
          phase = .done
        }
        return
      }
    }
  }

  func seed() {
    guard let v = try? volume(ns) else { return }
    if (try? v.stat("home")) == nil { _ = try? v.makeFolder(in: "", named: "home") }
    for n in ["a.md", "b.md"] where (try? v.stat("home/" + n)) == nil {
      _ = try? v.makeFile(in: "home", named: n, contents: Array("# \(n)\n".utf8))
    }
  }
}

/// A plumber port read in a thread of its own: each message comes to the loop through the session.
func listen(_ ns: Namespace, port: String, find: Bool, _ session: Session, _ host: Host) -> Bool {
  guard let cap = try? ns.connect("/svc/plumber/" + port) else { return false }
  let raw = cap.release()
  let handed = Handed((session, host))
  _ = try? Thread.spawn {
    guard let (session, host) = handed.take() else { return }
    guard var file = try? NodeIPC.NodeClient(capability: Handle(raw: raw)) else { return }
    while let bytes = try? file.read(offset: 0, max: 1 << 16) {
      // The loop runs the handler on its own thread, ahead of its next frame.
      session.deliver { host.routed(find: find, bytes) }
    }
  }
  return true
}

func run(_ startup: UInt64) throws -> UInt64 {
  let started = try Startup.run(at: startup)
  let testing = started.args.count > 1 && started.args[1] == "test"
  let ns = Namespace()
  var i = 0
  while i < started.names.count {
    if let h = started.take(HandleType.nsDir, argument: UInt32(i)) { try ns.mount(h, at: started.names[i]) }
    i += 1
  }
  let session = try Session()
  session.appName = "Tracker"
  session.stayOpen = true
  let host = Host(ns: ns, session: session)
  if testing { host.seed() }
  let app = try FolderWindow(path: "", volume: try volume(ns), host: host)
  let root = try session.open(ns, app, width: 640, height: 420)
  root.onCloseRequested = { host.close(app) }
  root.onMoved = { x, y in app.moved(x: x, y: y) }
  let feed = try Feed.folder("", volume: try volume(ns), window: app, wake: session.waker)
  host.folders.append(("", root, app, feed))

  // The plumber's rules for Tracker's two ports (once), then the ports.
  if var rules = try? ns.open("/svc/plumber/rules"), let current = try? rules.readText(), !has(current, "plumb to folder") {
    try? rules.writeText(
      "type is folder\nplumb to folder\n\ntype is text\ndata matches '/data(/[^.]*)?'\nplumb to folder\n\ntype is tracker/find\nplumb to find\n")
  }
  var listening = 0
  if listen(ns, port: "find", find: true, session, host) { listening += 1 }
  if listen(ns, port: "folder", find: false, session, host) { listening += 1 }
  say("listening on \(listening) ports")

  var reported = false
  let ticking = Locked<Bool>(true)
  if testing {
    host.phase = .find
    let waker = session.waker
    _ = try? Thread.spawn {
      while ticking.withLock({ $0 }) {
        sleep(until: Clock.monotonic() + 2_000_000)
        waker()
      }
    }
    session.onWake = { host.advance() }
  }
  session.afterFrame = {
    if !reported && app.loaded {
      reported = true
      say("window drawn, \(app.folder.entries.count) entries")
    }
    host.afterFrame()
    if host.phase == .done { ticking.withLock { $0 = false } }
    return false
  }
  session.run()
  return 0
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do { Process.exit(code: try run(startup)) } catch { Log.write("athanor: tracker: FAILED\n"); Process.exit(code: 1) }
}
