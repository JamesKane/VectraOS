// [BM] console on Athanor: the system log in a window of Radharc's. The kernel keeps every byte its console shows in one OVERWRITE ring (the
// one ring format, 64-byte records: sequence, time, core and length, up to 40 bytes of text); this program maps it read only (its LOG handle),
// reads it from the oldest record kept, and draws the text into the one image of a window titled "System log" (Croi's console, in a window
// from the first). Its tree, served at its `user0` endpoint: `status` (the grid, records read and missed, frames presented) and `screen`
// (the grid's text, a row a line) and `kprint` (the log as text: the last 64 KiB of lines, then each line as it comes).
import Console
import IPC
import Node
import Radharc
import Ring
import Sys

/// The ring's shape, as the kernel makes it (kernel/src/Log.swift).
enum LogRing {
  static let slotSize = 64
  static let slotCount = 512
  static let format: UInt64 = 0x4c4f_4701
}

/// The log as text for `kprint`: its last `limit` bytes of lines, each record's as the screen shows it, and where they start in all the log has had,
/// so each reader keeps its own place.
final class Kept: @unchecked Sendable {
  let lock = Lock()
  var bytes: [UInt8] = []
  /// The offset of `bytes[0]` in the whole log.
  var start: UInt64 = 0
  /// Told when lines come (the tree's `ready` for the stream).
  var added: (@Sendable () -> Void)?
  static let limit = 65536

  func append(_ line: [UInt8]) {
    let tell = lock.withLock { () -> (@Sendable () -> Void)? in
      bytes += line
      if bytes.count > Self.limit {
        let cut = bytes.count - Self.limit
        bytes.removeFirst(cut)
        start += UInt64(cut)
      }
      return added
    }
    tell?()
  }

  /// A reader from the oldest line kept: up to `max` bytes from its place (moved up to what is kept, if the log has passed it), nil when it has
  /// read everything so far (its read waits).
  func reader() -> NodeStreamChannel {
    var at = lock.withLock { start }
    return NodeStreamChannel(take: { [self] max in
      lock.withLock { () -> [UInt8]? in
        if at < start { at = start }
        let end = start + UInt64(bytes.count)
        guard at < end else { return nil }
        let from = Int(at - start), n = Swift.min(max, Int(end - at))
        at += UInt64(n)
        return Array(bytes[from..<(from + n)])
      }
    })
  }
}

final class Shared: @unchecked Sendable {
  let lock = Lock()
  var grid: TextGrid
  var renderer: Renderer
  var records = 0
  var dropped: UInt64 = 0
  var frames = 0
  var presents: Int64 = 0
  var windowSize = (width: 0, height: 0)
  /// Whether the next text starts a line (it gets its time).
  var atLineStart = true
  let kept = Kept()

  init(grid: TextGrid, renderer: Renderer) {
    self.grid = grid
    self.renderer = renderer
  }

  /// A record's text shown: a line's first gets `[sssss.mmm] ` before it. Under the lock.
  func show(time: UInt64, _ text: [UInt8]) {
    var line: [UInt8] = []
    defer { kept.append(line) }
    for b in text {
      if atLineStart {
        let ms = time / 1_000_000
        var head = "["
        let s = String(ms / 1000)
        for _ in s.utf8.count..<5 { head += "0" }
        head += s + "."
        let m = String(ms % 1000)
        for _ in m.utf8.count..<3 { head += "0" }
        head += m + "] "
        grid.write(Array(head.utf8))
        line += Array(head.utf8)
        atLineStart = false
      }
      line.append(b)
      grid.write([b])
      if b == 0x0A { atLineStart = true }
    }
  }
}

/// The window: one image drawn into, presented with a fence.
final class LogWindow {
  var client: RadharcIPC.WindowClient
  let mapping: Mapping
  let fence: Counter
  let width: Int
  let height: Int
  var seq: UInt64
  var number: Int64 = 0
  var credits = 1
  var owed = true

  init(client: consuming RadharcIPC.WindowClient, mapping: consuming Mapping, fence: consuming Counter, width: Int, height: Int, seq: UInt64) {
    self.client = client
    self.mapping = mapping
    self.fence = fence
    self.width = width
    self.height = height
    self.seq = seq
  }

  var pixels: UnsafeMutableRawPointer { unsafe mapping.address }

  /// Opens "System log": the screen less a margin, in whole cells.
  static func open(_ ns: Namespace, font: Font) -> LogWindow? {
    guard let cap = try? ns.connect("/svc/windows/compositor"), let session = try? IPCSession.attach(to: cap) else { return nil }
    var compositor = RadharcIPC.CompositorClient(session: session)
    guard let screen = try? compositor.screen() else { return nil }
    // In the lower part of the screen: a program's first windows open about the middle and near the top, and a log in the way would hide them.
    let top = Int(screen.height) * 11 / 20
    let columns = min(100, (Int(screen.width) - 64) / font.width)
    let rows = min(30, (Int(screen.height) - top - 24) / font.height)
    guard columns > 0, rows > 0 else { return nil }
    let width = columns * font.width, height = rows * font.height
    guard let opened = try? compositor.open(title: "System log", width: UInt32(width), height: UInt32(height)) else { return nil }
    var wcap: Handle?, input: Handle?, bell: Handle?
    let first = opened.take(window: &wcap, input: &input, doorbell: &bell)
    guard let wc = wcap, let wsession = try? IPCSession.attach(to: wc) else { return nil }
    var client = RadharcIPC.WindowClient(session: wsession)
    let bytes = width * height * 4
    guard let memory = try? Memory.create(pages: UInt64((bytes + 4095) / 4096)), let mapping = try? Mapping(memory, length: UInt64(bytes)),
      let fence = try? Counter.create(), let theirs = try? fence.duplicate(), let shared = try? memory.duplicate(Rights.mapRead | Rights.grant)
    else { return nil }
    var fenceMemory: Handle?, fenceSignal: Handle?
    theirs.take(memory: &fenceMemory, signal: &fenceSignal)
    guard let fm = fenceMemory, let fs = fenceSignal,
      (try? client.addImage(id: 1, vmo: shared, width: UInt32(width), height: UInt32(height), stride: UInt32(width), fence: fm, signal: fs)) != nil
    else { return nil }
    _ = consume input
    _ = consume bell
    try? client.place(x: Int32(max(0, (Int(screen.width) - width) / 2)), y: Int32(top))
    return LogWindow(client: client, mapping: mapping, fence: fence, width: width, height: height, seq: first.seq)
  }

  /// Takes the events waiting (a configure's sequence, a frame's credit), for up to `deadline`; then presents what is owed.
  func events(until deadline: Int64) {
    while let e = try? client.nextEvent(deadline: deadline) {
      switch e {
      case .configure(let c): seq = c.seq
      case .frame(let f): credits = Int(f.credits)
      default: break
      }
      if Clock.monotonic() >= deadline { break }
    }
    present()
  }

  func present() {
    guard credits > 0, owed else { return }
    owed = false
    credits -= 1
    number += 1
    try? fence.add(1)
    let all = RadharcIPC.Area(x: 0, y: 0, width: Int32(width), height: Int32(height))
    do {
      try client.present(seq: seq, width: UInt32(width), height: UInt32(height), layers: [RadharcIPC.Layer(image: 1, color: 0, area: all)],
                         damage: [], acquire: number, number: number)
    } catch {
      owed = true
      credits = 0
    }
  }
}

func readLog(_ shared: Shared, _ window: LogWindow, _ base: UInt, _ ringSize: Int) {
  guard var ring = unsafe NativeRing(attaching: UnsafeMutableRawPointer(bitPattern: base)!, size: ringSize, producer: false, slotSize: LogRing.slotSize,
                                     format: LogRing.format, flags: RingLayout.overwrite)
  else { Log.write("athanor: console: the log is not a ring of its kind\n"); return }
  var slot = [UInt8](repeating: 0, count: LogRing.slotSize)
  while true {
    var dropped: UInt64 = 0
    var any = false
    while unsafe slot.withUnsafeMutableBytes({ unsafe ring.read(to: $0.baseAddress!, dropped: &dropped) }) {
      let time = (0..<8).reduce(UInt64(0)) { $0 | UInt64(slot[8 + $1]) << (8 * UInt64($1)) }
      let length = min(Int(slot[18]) | Int(slot[19]) << 8, 40)
      shared.lock.withLock {
        shared.show(time: time, Array(slot[24..<24 + length]))
        shared.records += 1
      }
      any = true
    }
    if any || dropped > 0 {
      shared.lock.withLock {
        shared.dropped += dropped
        let dirty = shared.grid.dirty
        shared.frames += 1
        _ = shared.renderer.render(&shared.grid)
        if dirty.contains(true) { window.owed = true }
      }
    }
    window.events(until: Clock.monotonic() + 100_000_000)
    shared.lock.withLock { shared.presents = window.number }
  }
}

func run(_ started: Startup) throws {
  let ns = try Namespace(started)
  guard let endpoint = started.take(HandleType.user0), let logMemory = started.take(HandleType.log) else { throw Status.invalid }
  let ringSize = RingLayout.size(slotSize: LogRing.slotSize, count: LogRing.slotCount)!
  let logMapping = try Mapping(logMemory, length: UInt64(ringSize), writable: false)
  guard unsafe NativeRing(attaching: unsafe logMapping.address, size: ringSize, producer: false, slotSize: LogRing.slotSize, format: LogRing.format,
                          flags: RingLayout.overwrite) != nil
  else { throw Status.invalid }
  let logBase = UInt(bitPattern: unsafe logMapping.address)
  let font = Font.spleen8x16
  guard let window = LogWindow.open(ns, font: font) else { throw Status.unsupported }
  let columns = window.width / font.width, rows = window.height / font.height
  let renderer = unsafe Renderer(unsafe: window.pixels, width: window.width, height: window.height, stride: window.width, format: .rgbx888, font: font)
  let shared = Shared(grid: TextGrid(columns: columns, rows: rows), renderer: renderer)
  Log.write("athanor: console: the system log in a window, \(window.width)x\(window.height), \(columns)x\(rows) cells\n")
  let tree = Tree()
  let view = tree.makeView()
  _ = view.text("status", read: {
    shared.lock.withLock {
      "grid \(shared.grid.columns)x\(shared.grid.rows)\nfont spleen \(font.width)x\(font.height)\nrecords \(shared.records) dropped \(shared.dropped)\n"
        + "frames \(shared.frames) presents \(shared.presents)\nwindow \(shared.windowSize.width)x\(shared.windowSize.height)\n"
    }
  })
  _ = view.text("screen", read: {
    var out = ""
    shared.lock.withLock { for r in 0..<shared.grid.rows { out += shared.grid.text(r) + "\n" } }
    return out
  })
  let kprint = view.stream("kprint", NodeStream(perChannel: { shared.kept.reader() }))
  shared.kept.lock.withLock { shared.kept.added = { tree.ready(kprint) } }
  shared.lock.withLock { shared.windowSize = (window.width, window.height) }
  _ = try Thread.spawn { readLog(shared, window, logBase, ringSize) }.release()
  ipcOnGone = { session, node in if session != 0 { tree.sessionEnded(session, node: node) } }
  ipcOnAttach = { session, node in tree.sessionAttached(session, node: node) }
  let service = IPCService(endpoint: endpoint, rootNode: view.base.id)
  var server = NodeIPC.NodeServer(impl: TreeServer(tree: tree))
  server.connection.deferral = tree.deferral
  ipcAfterServe = { tree.commitWaits() }
  try service.serve(&server)
  withExtendedLifetime(logMapping) {}
}

@_cdecl("user_main")
public func userMain(_ startup: UInt64, _ unused: UInt64) {
  do {
    let started = try Startup.run(at: startup)
    try run(started)
  } catch { Process.exit(code: 0xe001) }
  Process.exit(code: 0)
}
