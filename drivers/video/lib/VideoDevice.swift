// SPDX-License-Identifier: BSD-3-Clause

// The video class's directory (D207 point 1), which a host serves in a
// NodeTree: the engine's host at /dev/video/N (devmgr binds it), the software
// host at /svc/video-soft.
//
//     caps       the codecs and directions, the formats, the cores and sessions
//     status     the device's state, as its driver says it, and the budgets
//     clone      read once: opens a session and gives its number
//     S/ctl      a session's control lines; a read waits for the next event line
//     S/status   the session's counters
//     S/in       a port: the client attaches its ring pair, its pool of VMOs
//     S/out      and its timeline here
//
// A session lasts until `close`, which takes its directory away.

import IPC
import Node
import Sys

/// A codec a device offers, in one direction, for `caps`.
public struct CodecEntry: Sendable {
  public var name: String
  public var direction: VideoDirection
  public var formats: [FrameFormat]
  /// Profiles and levels, as words, or `-` where the device's host doesn't say.
  public var profiles: String
  public var levels: String
  /// The largest picture, or 0 where it isn't said.
  public var maxWidth: Int
  public var maxHeight: Int

  public init(name: String, direction: VideoDirection, formats: [FrameFormat], profiles: String = "-",
              levels: String = "-", maxWidth: Int = 0, maxHeight: Int = 0) {
    self.name = name
    self.direction = direction
    self.formats = formats
    self.profiles = profiles
    self.levels = levels
    self.maxWidth = maxWidth
    self.maxHeight = maxHeight
  }
}

/// What a device is: its name, its codecs and how a session gets its engine.
public struct VideoDeviceSpec: Sendable {
  public var name: String
  public var catalog: [CodecEntry]
  /// The engine for a codec in a direction, or nil if the device has none.
  public var make: @Sendable (String, VideoDirection) -> SessionEngine?
  /// The engine's hardware session slots (0: none, a software device).
  public var lsids: Int
  public var cores: Int
  /// What a client's sessions may hold of the host's memory in all.
  public var budget: Int
  /// What a session holds from `clone` on, charged then.
  public var sessionBytes: Int
  /// Whether sessions can be opened (the engine is up).
  public var ready: @Sendable () -> Bool

  public init(name: String, catalog: [CodecEntry], make: @escaping @Sendable (String, VideoDirection) -> SessionEngine?,
              lsids: Int = 0, cores: Int = 0, budget: Int, sessionBytes: Int,
              ready: @escaping @Sendable () -> Bool = { true }) {
    self.name = name
    self.catalog = catalog
    self.make = make
    self.lsids = lsids
    self.cores = cores
    self.budget = budget
    self.sessionBytes = sessionBytes
    self.ready = ready
  }
}

/// A cursor over a session's events, or a flag, for one channel.
final class ChannelState: @unchecked Sendable {
  var cursor = 0
  var done = false
}

public final class VideoDevice: @unchecked Sendable {
  public let spec: VideoDeviceSpec
  let tree: NodeTree
  let lock = Lock()
  var sessions: [VideoSession] = []
  var nodes: [(id: Int, node: TreeNode)] = []
  var nextID = 0
  var lsids: LSIDMap
  var clones: UInt64 = 0
  var refusals: UInt64 = 0
  /// Copies counted by sessions that have ended.
  var endedCopies: UInt64 = 0
  let driverStatus: @Sendable () -> String
  /// What the device's sessions hold of the host's memory, against `spec.budget`.
  let account: ClientAccount

  /// `status` is the device's own state, as its driver tells it (shown above the class's lines).
  public init(tree: NodeTree, spec: VideoDeviceSpec, status: @escaping @Sendable () -> String = { "" }) {
    self.tree = tree
    self.spec = spec
    lsids = LSIDMap(count: spec.lsids)
    driverStatus = status
    account = ClientAccount(limit: spec.budget)
  }

  /// Places `caps`, `status` and `clone` in the tree.
  public func install() {
    tree.text("caps", read: { [self] in capsText })
    tree.text("status", read: { [self] in statusText })
    tree.stream("clone", NodeStream(perChannel: { [self] in
      // One read of a channel opened at clone makes a session. The class can't tell its callers
      // apart (Node names no peer), so one account is the whole device's.
      let state = ChannelState()
      return NodeStreamChannel(take: { [self] _ throws(NodeError) -> [UInt8]? in
        if state.done { return [] }
        state.done = true
        let s = try open()
        return Self.numberLine(s.id)
      })
    }))
  }

  /// A number and a line end, as `clone` gives it. (Strings are made here, not in
  /// the closures that serve the files.)
  static func numberLine(_ n: Int) -> [UInt8] { Array("\(n)\n".utf8) }

  /// An event line and its line end, at most `max` bytes.
  static func eventBytes(_ line: String, max: Int) -> [UInt8] {
    var bytes = Array(line.utf8)
    bytes.append(0x0A)
    if bytes.count > max { bytes.removeSubrange(max...) }
    return bytes
  }

  // MARK: Sessions

  /// A session, charged to `account`: its directory in the tree.
  func open() throws(NodeError) -> VideoSession {
    guard spec.ready() else { throw .io }
    guard account.charge(spec.sessionBytes) else {
      lock.withLock { refusals += 1 }
      throw .denied
    }
    let (id, slot) = lock.withLock { () -> (Int, Int?) in
      let n = nextID
      nextID += 1
      clones += 1
      return (n, lsids.assign(n))
    }
    let s = VideoSession(id: id, lsid: slot, spec: spec, account: account)
    s.charged = spec.sessionBytes
    place(s)
    lock.withLock { sessions.append(s) }
    return s
  }

  func place(_ s: VideoSession) {
    let dir = tree.directory("\(s.id)")
    let ctl = tree.stream("\(s.id)/ctl", NodeStream(perChannel: {
      let state = ChannelState()
      state.cursor = s.eventEnd
      return NodeStreamChannel(take: { max throws(NodeError) -> [UInt8]? in
        if let (line, next) = s.event(at: state.cursor) {
          state.cursor = next
          return VideoDevice.eventBytes(line, max: max)
        }
        return s.isClosed ? [] : nil
      }, write: { data throws(NodeError) -> UInt32? in
        guard let text = String(validating: data, as: UTF8.self) else { throw .invalid }
        try s.command(text)
        return UInt32(data.count)
      })
    }))
    tree.text("\(s.id)/status", read: { s.statusText })
    for role in [PortRole.input, .output] {
      tree.stream("\(s.id)/\(role.name)", NodeStream(perChannel: {
        let state = ChannelState()
        return NodeStreamChannel(take: { _ throws(NodeError) -> [UInt8]? in
          if state.done { return [] }
          state.done = true
          return Array(s.portText(role).utf8)
        }, attach: { bulk, dispatcher throws(NodeError) in
          try s.attach(role, bulk, dispatcher)
        })
      }))
    }
    let tree = self.tree
    s.notify = { tree.ready(ctl) }
    s.onClose = { [self] ended in ended.sessionEnded(self, dir) }
    lock.withLock { nodes.append((s.id, dir)) }
  }

  func ended(_ s: VideoSession, _ dir: TreeNode) {
    let first = lock.withLock { () -> Bool in
      guard sessions.contains(where: { $0 === s }) else { return false }
      sessions.removeAll { $0 === s }
      nodes.removeAll { $0.id == s.id }
      lsids.release(s.id)
      endedCopies &+= s.copies
      return true
    }
    if first { tree.remove(dir) }
  }

  /// Ends every session: the device is going.
  public func closeAll() {
    let all = lock.withLock { sessions }
    for s in all { s.close() }
  }

  // MARK: Text

  public var capsText: String {
    var s = "device \(spec.name)\ncores \(spec.cores)\nlsids \(spec.lsids)\n"
    s += "sessions \(lock.withLock { sessions.count })\n"
    for e in spec.catalog {
      s += "codec \(e.name) \(e.direction.name) formats"
      for f in e.formats { s += " \(f.name)" }
      s += " profiles \(e.profiles) levels \(e.levels) max "
      if e.maxWidth > 0 { s += "\(e.maxWidth)x\(e.maxHeight)\n" } else { s += "-\n" }
    }
    return s
  }

  public var statusText: String {
    var s = driverStatus()
    if !s.isEmpty && s.utf8.last != 0x0A { s += "\n" }
    let (open, clones, refusals, copies, used) = lock.withLock { () -> (Int, UInt64, UInt64, UInt64, Int) in
      var c = endedCopies
      var u = 0
      for x in sessions { c &+= x.copies }
      for i in 0..<lsids.count where lsids.owner[i] != nil { u += 1 }
      return (sessions.count, self.clones, self.refusals, c, u)
    }
    s += "class sessions \(open) clones \(clones) refused \(refusals)\n"
    s += "lsids \(used) of \(spec.lsids) in use\n"
    s += "memory \(account.charged) of \(spec.budget) session \(spec.sessionBytes) refused \(account.refusals)\n"
    s += "budget name=video.copies value=\(copies) unit=bytes limit=0\n"
    return s
  }
}

extension VideoSession {
  /// Whether `close` has run.
  var isClosed: Bool { sync { state == .closed } }

  /// A port's line: what is attached to it.
  public func portText(_ role: PortRole) -> String {
    sync {
      let p = port(role)
      var s = "\(role.name) rings "
      if let r = p.rings { s += "\(r.sqSlots) \(r.cqSlots)" } else { s += "-" }
      s += " pool \(p.pool.count) held \(p.held.count) submitted \(p.submitted) completed \(p.completed)"
      return s + " refused \(p.refused)\n"
    }
  }

  func sessionEnded(_ device: VideoDevice, _ dir: TreeNode) { device.ended(self, dir) }
}

extension VideoDevice {
  /// Works every session whose engine works by itself (`SessionEngine.isAsynchronous`): takes what it finished and
  /// gives it what the clients submitted. True while some engine still has work in flight, so the caller polls again.
  public func pollEngines() -> Bool {
    let all = lock.withLock { sessions }
    var busy = false
    for s in all where s.pollEngine() { busy = true }
    return busy
  }
}
