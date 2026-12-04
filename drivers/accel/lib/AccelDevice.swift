// SPDX-License-Identifier: BSD-3-Clause

// The accelerator class's directory (D208 point 1), which a host serves in a NodeTree: the unit's host at
// /dev/accel/N (devmgr binds it).
//
//     caps       the backend, its target, its cores and the artifact kinds it takes
//     status     the device's state, as its driver says it, and the class's lines and budgets
//     clone      read once: opens a session and gives its number
//     S/ctl      a session's control lines (`load`, `unload`, `abort`, `close`); a read waits for the next event
//     S/status   the session's model, tensors, counters and budgets
//     S/model    a port: the client attaches a model container (a `.vxm`) here, and writes `load` to ctl
//     S/io       a port: the client attaches its ring pair, its tensor buffers and its timeline here
//
// A session lasts until `close`, which takes its directory away. The device's jobs run one at a time on a worker the
// program starts (`runNext`), taking the sessions' queues in turn.

import IPC
import Node
import Sys

/// A cursor over a session's events, or a flag, for one channel.
final class AccelChannelState: @unchecked Sendable {
  var cursor = 0
  var done = false
}

public final class AccelDevice: @unchecked Sendable {
  public let backend: AccelBackend
  let tree: NodeTree
  let lock = Lock()
  var sessions: [AccelSession] = []
  var nodes: [(id: Int, node: TreeNode)] = []
  var nextID = 0
  var turn = 0
  var clones: UInt64 = 0
  var refusals: UInt64 = 0
  let driverStatus: @Sendable () -> String
  public let account: AccelBudget
  /// What a session holds from `clone` on, charged then.
  public let sessionBytes: Int
  /// Told that a job is waiting: the program's worker should call `runNext`.
  public var wake: @Sendable () -> Void = {}

  /// `status` is the device's own state, as its driver tells it (shown above the class's lines).
  public init(tree: NodeTree, backend: AccelBackend, budget: Int, sessionBytes: Int = 64 * 1024,
              status: @escaping @Sendable () -> String = { "" }) {
    self.tree = tree
    self.backend = backend
    account = AccelBudget(limit: budget)
    self.sessionBytes = sessionBytes
    driverStatus = status
  }

  /// Places `caps`, `status` and `clone` in the tree.
  public func install() {
    tree.text("caps", read: { [self] in capsText })
    tree.text("status", read: { [self] in statusText })
    tree.stream("clone", NodeStream(perChannel: { [self] in
      // One read of a channel opened at clone makes a session. The class can't tell its callers apart (Node names
      // no peer), so one budget is the whole device's.
      let state = AccelChannelState()
      return NodeStreamChannel(take: { [self] _ throws(NodeError) -> [UInt8]? in
        if state.done { return [] }
        state.done = true
        let s = try open()
        return Array("\(s.id)\n".utf8)
      })
    }))
  }

  /// An event line and its line end, at most `max` bytes.
  static func eventBytes(_ line: String, max: Int) -> [UInt8] {
    var bytes = Array(line.utf8)
    bytes.append(0x0A)
    if bytes.count > max { bytes.removeSubrange(max...) }
    return bytes
  }

  // MARK: Sessions

  func open() throws(NodeError) -> AccelSession {
    guard backend.ready else { throw .io }
    guard account.charge(sessionBytes) else {
      lock.withLock { refusals += 1 }
      throw .denied
    }
    let id = lock.withLock { () -> Int in
      let n = nextID
      nextID += 1
      clones += 1
      return n
    }
    let s = AccelSession(id: id, backend: backend, account: account)
    s.charged = sessionBytes
    place(s)
    lock.withLock { sessions.append(s) }
    return s
  }

  func place(_ s: AccelSession) {
    let dir = tree.directory("\(s.id)")
    let ctl = tree.stream("\(s.id)/ctl", NodeStream(perChannel: {
      let state = AccelChannelState()
      state.cursor = s.eventEnd
      return NodeStreamChannel(take: { max throws(NodeError) -> [UInt8]? in
        if let (line, next) = s.event(at: state.cursor) {
          state.cursor = next
          return AccelDevice.eventBytes(line, max: max)
        }
        return s.isClosed ? [] : nil
      }, write: { data throws(NodeError) -> UInt32? in
        guard let text = String(validating: data, as: UTF8.self) else { throw .invalid }
        try s.command(text)
        return UInt32(data.count)
      })
    }))
    tree.text("\(s.id)/status", read: { s.statusText })
    for port in [AccelSession.Port.model, .io] {
      tree.stream("\(s.id)/\(port.name)", NodeStream(perChannel: {
        let state = AccelChannelState()
        return NodeStreamChannel(take: { _ throws(NodeError) -> [UInt8]? in
          if state.done { return [] }
          state.done = true
          return Array(s.portText(port).utf8)
        }, attach: { bulk, dispatcher throws(NodeError) in
          try s.attach(port, bulk, dispatcher)
        })
      }))
    }
    let tree = self.tree
    s.notify = { tree.ready(ctl) }
    s.work = { [self] in wake() }
    s.onClose = { [self] ended in ended.sessionEnded(self, dir) }
    lock.withLock { nodes.append((s.id, dir)) }
  }

  func ended(_ s: AccelSession, _ dir: TreeNode) {
    let first = lock.withLock { () -> Bool in
      guard sessions.contains(where: { $0 === s }) else { return false }
      sessions.removeAll { $0 === s }
      nodes.removeAll { $0.id == s.id }
      return true
    }
    if first { tree.remove(dir) }
  }

  /// Ends every session: the device is going.
  public func closeAll() {
    let all = lock.withLock { sessions }
    for s in all { s.close() }
  }

  // MARK: The worker

  /// Runs one queued job, if some session has one, taking the sessions in turn: false if there was none. The program's
  /// worker thread calls it while it returns true, and again when `wake` is told.
  public func runNext() -> Bool {
    let all = lock.withLock { () -> [AccelSession] in
      turn += 1
      return sessions
    }
    guard !all.isEmpty else { return false }
    let start = lock.withLock { turn } % all.count
    for k in 0..<all.count {
      if let w = all[(start + k) % all.count].takeWork() {
        w.run()
        return true
      }
    }
    return false
  }

  // MARK: Text

  public var capsText: String {
    var s = "device \(backend.name)\ntarget \(backend.target)\ncores \(backend.cores)\n"
    s += "sessions \(lock.withLock { sessions.count })\n"
    s += "jobs 1 at a time\n"
    for k in backend.kinds { s += "kind \(k)\n" }
    return s
  }

  public var statusText: String {
    var s = driverStatus()
    if !s.isEmpty && s.utf8.last != 0x0A { s += "\n" }
    let (open, clones, refusals, copies) = lock.withLock { () -> (Int, UInt64, UInt64, UInt64) in
      var c: UInt64 = 0
      for x in sessions { c &+= x.sync { x.copies } }
      return (sessions.count, self.clones, self.refusals, c)
    }
    s += "class sessions \(open) clones \(clones) refused \(refusals)\n"
    s += "memory \(account.charged) of \(account.limit) session \(sessionBytes) refused \(account.refusals)\n"
    s += "budget name=accel.copies value=\(copies) unit=bytes limit=0\n"
    return s
  }
}

extension AccelSession {
  func sessionEnded(_ device: AccelDevice, _ dir: TreeNode) { device.ended(self, dir) }
}
