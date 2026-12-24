// SPDX-License-Identifier: BSD-3-Clause

// A service: one endpoint and a table of the badges it has minted. A badge is one of two things: a SESSION (a client's Memory mapped
// here, and the node it is bound to) or a NODE CAPABILITY (names a node, travels freely, and is turned into a session by an `attach` call made
// on it). The unbadged endpoint attaches to the service's root node. The kernel's BADGE_GONE notice ends a session or releases a node
// capability. The server code asks `ipcCurrent` which session and node a request came on.

import Sys

public struct IPCContext {
  /// The session (badge value) the request came on, 0 for a call on a node capability.
  public var session: UInt64
  /// The node the session (or capability) is bound to.
  public var node: UInt64
}

nonisolated(unsafe) public var ipcCurrent = IPCContext(session: 0, node: 0)
/// Sessions attached to the service in this program (one service per program), for tests and gauges.
nonisolated(unsafe) public var ipcLiveSessions = 0
/// Called with (session, node) when a session attaches.
nonisolated(unsafe) public var ipcOnAttach: ((UInt64, UInt64) -> Void)? = nil
/// Called with (session, node) when a session ends, and with (0, node) when a node capability's last copy closes.
nonisolated(unsafe) public var ipcOnGone: ((UInt64, UInt64) -> Void)? = nil
/// Called on the serve thread after each request is served (a held call has its token parked by then).
nonisolated(unsafe) public var ipcAfterServe: (() -> Void)? = nil

public final class IPCService {
  public let endpoint: Handle
  /// The program's service, for code that serves requests (a handler that opens a node gives a capability for it).
  nonisolated(unsafe) public static var current: IPCService? = nil
  /// The node an attach on the unbadged endpoint binds to.
  public var rootNode: UInt64 = 0
  // Entry i is badge value i + 1: kind 0 free, 1 session, 2 node capability.
  var kinds: [UInt8] = []
  var nodes: [UInt64] = []
  var bases: [UInt64] = []
  var sizes: [UInt64] = []
  var sinks: [IPCEventSink?] = []
  /// Guards the tables against `connection(for:)`, which other threads call (a render thread sending an event): the serve thread alone changes them, and holds it while it does.
  let tableLock = Lock()
  /// This instance's epoch (Process.epoch: the launcher's count of the starts of this service): the high half of every badge value it mints, so a
  /// badge a client holds from a former instance is refused here and never taken for a session of this one.
  public let epoch: UInt64 = Process.epoch

  func wire(_ id: Int) -> UInt64 { epoch << 32 | UInt64(id + 1) }
  /// The table's value of a badge that came in: 0 for none, nil for another instance's.
  func local(_ badge: UInt64) -> UInt64? { badge == 0 ? 0 : (badge >> 32 == epoch ? badge & 0xffff_ffff : nil) }

  public init(endpoint: consuming Handle, rootNode: UInt64 = 0) { self.endpoint = endpoint; self.rootNode = rootNode; IPCService.current = self }

  /// How many sessions are attached.
  public var sessions: Int {
    var n = 0
    for k in kinds where k == 1 { n += 1 }
    return n
  }

  func allocate() -> Int {
    var id = 0
    while id < kinds.count, kinds[id] != 0 { id += 1 }
    if id == kinds.count { kinds.append(0); nodes.append(0); bases.append(0); sizes.append(0); sinks.append(nil) }
    return id
  }

  /// A capability naming `node`: a badge handle to give away. Its last close tells `ipcOnGone`.
  public func mint(node: UInt64) throws(Status) -> Handle {
    tableLock.lock(); defer { tableLock.unlock() }
    let id = allocate()
    let badge = try Endpoint.badge(endpoint, value: wire(id))
    kinds[id] = 2; nodes[id] = node
    return badge
  }

  /// Serves calls until the endpoint ends, giving each request to `server`.
  public func serve<S: IPCServing & ~Copyable>(_ server: inout S) throws(Status) {
    var m = Message()
    while true {
      let got: Received
      do { got = try Endpoint.receive(endpoint, into: &m) } catch {
        if error == .revoked || error == .badHandle { throw error }
        continue
      }
      if got.fromKernel {                                                     // BADGE_GONE: the badge's last handle closed
        if got.tag == 1, let b = local(got.badge) { end(badge: b) }
        continue
      }
      guard let badge = local(got.badge) else { IPCAttach.refuse(got.token, IPCTag.noSession, &m); continue }   // a former instance's
      switch got.tag {
      case 1: attach(&m, got.token, badge: badge)
      case IPCTag.inline, IPCTag.memory:
        guard let id = session(of: badge) else { IPCAttach.refuse(got.token, IPCTag.noSession, &m); continue }
        let region = IPCRegion(base: bases[id], size: sizes[id])
        guard let request = IPCAttach.unpack(&m, tag: got.tag, region: region) else { IPCAttach.refuse(got.token, IPCTag.malformed, &m); continue }
        ipcCurrent = IPCContext(session: badge, node: nodes[id])
        do throws(IPCError<Never>) { try server.handle(request, token: got.token, region: region) } catch {}
        ipcAfterServe?()
      default:
        IPCAttach.refuse(got.token, IPCTag.malformed, &m)
      }
    }
  }

  /// A connection that sends events to the client of `session` (the badge value a request came on, `ipcCurrent.session`); nil if it has ended.
  public func connection(for session: UInt64) -> IPCServerConnection? {
    tableLock.lock(); defer { tableLock.unlock() }
    guard let id = self.session(of: session), let sink = sinks[id] else { return nil }
    var c = IPCServerConnection()
    c.sink = sink
    return c
  }

  func session(of badge: UInt64) -> Int? {
    guard badge >= 1, Int(badge) <= kinds.count, kinds[Int(badge) - 1] == 1 else { return nil }
    return Int(badge) - 1
  }

  /// attach: words version, bytes, then the session Memory (a handle). Made on the endpoint or on a node capability; answers with the
  /// session's badge.
  func attach(_ m: inout Message, _ token: consuming ReplyToken, badge: UInt64) {
    var node = rootNode
    if badge != 0 {
      guard badge <= UInt64(kinds.count), kinds[Int(badge) - 1] == 2 else { IPCAttach.refuse(token, IPCTag.noSession, &m); return }
      node = nodes[Int(badge) - 1]
    }
    guard var opened = IPCAttach.open(&m) else { IPCAttach.refuse(token, IPCTag.malformed, &m); return }
    let region = opened.region
    tableLock.lock()
    let id = allocate()
    guard let session = try? Endpoint.badge(endpoint, value: wire(id)) else {
      tableLock.unlock()
      IPCConnections.unmap(region)
      m.count = 0; m.handleCount = 0
      try? Endpoint.reply(token, tag: IPCTag.noSession, &m)
      return
    }
    kinds[id] = 1; nodes[id] = node; bases[id] = region.base; sizes[id] = region.size
    let sink = IPCEventSink()
    sink.open(doorbell: opened.doorbell.take()!, ring: region.base + region.size)
    sinks[id] = sink
    tableLock.unlock()
    ipcLiveSessions += 1
    ipcOnAttach?(UInt64(id + 1), node)
    m[0] = session.raw; m.count = 1; m.handleCount = 1
    try? Endpoint.reply(token, tag: 0, &m)                                   // the client holds the badge; ours closes with `session`
  }

  func end(badge: UInt64) {
    guard badge >= 1, Int(badge) <= kinds.count, kinds[Int(badge) - 1] != 0 else { return }
    let id = Int(badge) - 1
    if kinds[id] == 1 {
      sinks[id]?.close()
      try? Memory.unmap(bases[id], length: sizes[id] + IPCEventRing.bytes)
      ipcLiveSessions -= 1
      ipcOnGone?(badge, nodes[id])
    } else {
      ipcOnGone?(0, nodes[id])
    }
    tableLock.lock()
    kinds[id] = 0; nodes[id] = 0; bases[id] = 0; sizes[id] = 0; sinks[id] = nil
    tableLock.unlock()
  }
}
