// SPDX-License-Identifier: BSD-3-Clause

// cpu sessions over a serial link, in the clear: the terminal is whoever
// holds the link's other end (vx-cpu(1)'s `--socket`), so nothing is
// sealed and no key is asked for. The sessions come one after another on
// a stream that has no end between them: each opens with the command
// record (CpuProtocol), then carries the terminal's tree, as one over TCP
// does (Server.swift), and ends when the server writes how the program
// ended to the terminal's dev/exit. What comes after that write's reply
// is the next session's.

import CpuProtocol
import Gate
import IPC
import NineP
import Node
import Sys

public final class CpuLink: @unchecked Sendable {
  /// The largest 9P message asked for: what a virtio console's driver
  /// takes in one read.
  static let msize: UInt32 = 16384

  let namespace: Namespace
  let link: ByteStream
  let imports: IPCDispatcher
  let start: @Sendable (Namespace, String) -> CpuProgram?
  let log: @Sendable (String) -> Void
  /// What has come and belongs to the next session.
  let left = Locked<[UInt8]>([])

  /// Sessions over `link`, each a program `start` runs in a namespace made
  /// from `namespace`; `imports` serves the terminals' trees.
  public init(namespace: Namespace, link: ByteStream, imports: IPCDispatcher,
              log: @escaping @Sendable (String) -> Void = { print("cpu: \($0)") },
              start: @escaping @Sendable (Namespace, String) -> CpuProgram?) {
    self.namespace = namespace
    self.link = link
    self.imports = imports
    self.log = log
    self.start = start
  }

  /// Serves `sessions` sessions, or without end; returns before that only
  /// if the link ends.
  public func serve(_ sessions: Int? = nil) {
    var n = 0
    while sessions.map({ n < $0 }) ?? true {
      guard session() else { return }
      n += 1
    }
  }

  /// The next session, to its end; false if the link has ended.
  func session() -> Bool {
    let first = left.withLock { (b: inout [UInt8]) -> [UInt8] in
      defer { b = [] }
      return b
    }
    // No session hangs the link up.
    let raw = ByteStream(read: link.read, write: link.write, close: {})
    let command: [UInt8], stream: ByteStream
    do throws(GateError) { (command, stream) = try CpuServer.command(CpuServer.prefixed(first, raw)) } catch {
      log("no command: \(GateService.text(error))")
      return error != .closed
    }
    let text = String(decoding: command, as: UTF8.self)
    log("command \(text)")
    let client: NinePClient
    do throws(GateError) { client = try NinePClient(stream, msize: Self.msize) } catch {
      log("no terminal tree: \(GateService.text(error))")
      return error != .closed
    }
    let terminal = Import(client, dispatcher: imports)
    let said = Locked<[String]>([])
    let log = self.log
    terminal.sent = { path in
      // The terminal's files whose reads wait for it.
      guard path.count == 2, NodeIPC.same(path[0], "dev"), NodeIPC.same(path[1], "cons") || NodeIPC.same(path[1], "cpunote"),
            said.withLock({ (s: inout [String]) -> Bool in
              guard !s.contains(where: { NodeIPC.same($0, path[1]) }) else { return false }
              s.append(path[1])
              return true
            })
      else { return }
      log("a read of dev/\(path[1]) waits")
    }
    let status = run(text, terminal)
    var ended = true
    do throws(GateError) {
      let rest = try client.finish(writing: Array(status.utf8), to: ["dev", "exit"])
      left.withLock { $0 = rest }
    } catch {
      log("the terminal didn't take the exit: \(GateService.text(error))")
      ended = error != .closed
    }
    let peak = client.peakReads, rings = terminal.ringEntries
    if peak > 1 { log("at most \(peak) reads at once") }
    if rings.entries > 0 { log("rings: \(rings.entries) entries, \(rings.writes) writes") }
    log("session ended" + (status.isEmpty ? "" : ": " + status))
    return ended
  }

  /// The session's program, run to its end with the terminal's tree: how
  /// it ended.
  func run(_ command: String, _ terminal: Import) -> String {
    let ns: Namespace
    do throws(GateError) {
      ns = try CpuServer.namespace(namespace, terminal: try terminal.attach())
    } catch {
      let why = "no terminal tree: \(GateService.text(error))"
      log(why)
      return why
    }
    log("the terminal's tree is attached")
    guard let program = start(ns, command) else {
      log("can't start the session's program")
      return "can't start the session's program"
    }
    CpuServer.forwardNotes(ns, program)
    return program.wait()
  }

  /// The serial device at `path` as a link's stream, opened again when its
  /// driver has ended and is back; nil if there is no such device.
  public static func device(_ ns: Namespace, _ path: String) -> ByteStream? {
    guard let reading = try? ns.open(path), let writing = try? ns.open(path) else { return nil }
    let reader = Device(ns, path, reading), writer = Device(ns, path, writing)
    return ByteStream(
      read: { (max: Int) throws(GateError) -> [UInt8] in
        reader.retry { c in
          guard let b = try? c.read(offset: 0, max: UInt32(min(max, NodeIPC.maxIO))), !b.isEmpty else { return nil }
          return b
        }
      },
      write: { (bytes: [UInt8]) throws(GateError) -> Void in
        var at = 0
        while at < bytes.count {
          let piece = Array(bytes[at..<at + min(bytes.count - at, 4096)])
          at += writer.retry { c in
            guard let n = try? c.write(offset: 0, piece), n > 0 else { return nil }
            return Int(n)
          }
        }
      },
      close: {})
  }

  /// One opening of the device, used by one thread at a time.
  final class Device: @unchecked Sendable {
    let ns: Namespace
    let path: String
    var client: NodeIPC.NodeClient
    let lock = Lock()

    init(_ ns: Namespace, _ path: String, _ client: consuming NodeIPC.NodeClient) {
      self.ns = ns
      self.path = path
      self.client = client
    }

    /// `body`'s answer, asked of a new opening each time it has none.
    func retry<R>(_ body: (inout NodeIPC.NodeClient) -> R?) -> R {
      lock.lock()
      defer { lock.unlock() }
      while true {
        if let r = body(&client) { return r }
        sleep(until: Clock.monotonic() + 100_000_000)
        if let again = try? ns.open(path) { client = again }
      }
    }
  }
}
