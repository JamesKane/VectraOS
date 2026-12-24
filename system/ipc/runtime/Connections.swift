// SPDX-License-Identifier: BSD-3-Clause

// An endpoint's connections: the capabilities given out on it, the sessions
// attached through them, and the server that answers each session. It is
// the bookkeeping of a dispatcher's servers (Dispatcher.swift): the server a
// `Channel.create` pair's serving end was given to, and the connections a
// dispatcher makes on an endpoint of its own (`IPCDispatcher.connect`).
//
// A capability is a badge that names its connection. An attach on it makes a
// session, a badge again, with the server the connection has ready or, when
// it can make more, one of its own. A connection is over when its
// capability's last copy and its sessions' badges have closed, which the
// kernel says with BADGE_GONE.

import Sys

/// A server as the thread that serves it sees it: its requests, its wake,
/// and where its events go. One session at a time has it.
public final class IPCServed {
  /// The dispatcher's name for it (`wake`, `unwatch`).
  public internal(set) var id: UInt64 = 0
  var request: ((IPCMessage, consuming ReplyToken, IPCRegion) throws(IPCError<Never>) -> Void)?
  var wake: (() throws(IPCError<Never>) -> Void)?
  /// Lets go of the calls the server holds unanswered.
  let dropHeld: () -> Void
  let sink: IPCEventSink

  /// Holds a server where its closures can reach it.
  final class Box<S: IPCServing & ~Copyable> {
    var server: S
    init(_ server: consuming S) { self.server = server }
  }

  init<S: IPCServing & ~Copyable>(_ server: consuming S, wake: @escaping (inout S) throws(IPCError<Never>) -> Void) {
    sink = IPCEventSink()
    var server = server
    server.connection.sink = sink
    let box = Box(server)
    request = { (message: IPCMessage, token: consuming ReplyToken, region: IPCRegion) throws(IPCError<Never>) in
      try box.server.handle(message, token: token, region: region)
    }
    self.wake = { () throws(IPCError<Never>) in try wake(&box.server) }
    dropHeld = { box.server.connection.deferral?.dropAll() }
  }

  var isClosed: Bool { request == nil }

  /// Ends it: the server goes (with the calls it held), and its client is told.
  func close() {
    request = nil
    wake = nil
    sink.close()
  }
}

/// What one capability gives whoever attaches to it.
final class IPCGrant {
  /// The server ready for the next session.
  var ready: IPCServed?
  /// Makes a server for a session when none is ready; nil: one server,
  /// one session at a time.
  var more: (() -> IPCServed?)?
  /// Copies of the capability are open (an endpoint given away unbadged
  /// always counts as one).
  var held = true
  var sessions = 0
  /// A `pair`'s serving end, until something serves it or it is refused. Who attaches meanwhile waits, as on a channel nothing reads yet.
  var unserved: RawHandle?
  var waiting: [Waiting] = []

  final class Waiting {
    var token: ReplyToken?
    var m: Message
    init(_ token: consuming ReplyToken, _ m: Message) { self.token = consume token; self.m = m }
  }

  init(ready: IPCServed?, more: (() -> IPCServed?)?) { self.ready = ready; self.more = more }

  func next() -> IPCServed? {
    if let r = ready { ready = nil; return r }
    return more?()
  }
}

final class IPCConnections: @unchecked Sendable {
  enum Slot {
    case free
    case capability(IPCGrant)
    case session(IPCGrant, IPCServed, IPCRegion)
  }

  let endpoint: Handle
  /// What an attach on the endpoint itself, or on its pair's client end, gets.
  let own: IPCGrant?
  /// Slot i is badge value i + 1, under the epoch.
  var slots: [Slot] = []
  var free: [Int] = []
  /// Guards the slots: `connect` may come from any thread.
  let lock = Lock()
  let epoch: UInt64 = Process.epoch
  /// Told of a server that is over, and that the endpoint's own connection is.
  let ended: (IPCServed) -> Void
  let finished: () -> Void

  init(endpoint: consuming Handle, own: IPCGrant?, ended: @escaping (IPCServed) -> Void, finished: @escaping () -> Void) {
    self.endpoint = endpoint; self.own = own; self.ended = ended; self.finished = finished
  }

  /// Slots are dropped with their sessions' Memories.
  deinit {
    for s in slots { if case .session(_, _, let region) = s { Self.unmap(region) } }
  }

  static func unmap(_ region: IPCRegion) { try? Memory.unmap(region.base, length: region.size + IPCEventRing.bytes) }

  /// A badge naming `slot`, in the first free place.
  func mint(_ slot: Slot) throws(Status) -> Handle {
    lock.lock(); defer { lock.unlock() }
    let id: Int
    if let f = free.popLast() { id = f } else { id = slots.count; slots.append(.free) }
    do throws(Status) {
      let badge = try Endpoint.badge(endpoint, value: epoch << 32 | UInt64(id + 1))
      slots[id] = slot
      return badge
    } catch {
      free.append(id)
      throw error
    }
  }

  /// A new connection's capability.
  func connect(_ grant: IPCGrant) throws(Status) -> Handle { try mint(.capability(grant)) }

  /// The slot a badge names, nil for a former instance's.
  func index(_ badge: UInt64) -> Int? {
    guard badge >> 32 == epoch, badge & 0xffff_ffff != 0 else { return nil }
    let i = Int(badge & 0xffff_ffff) - 1
    return i < slots.count ? i : nil
  }

  func slot(_ badge: UInt64) -> Slot {
    lock.lock(); defer { lock.unlock() }
    guard let i = index(badge) else { return .free }
    return slots[i]
  }

  /// Serves one call, or notice, the endpoint received.
  func take(_ got: consuming Received, _ m: inout Message) {
    if got.fromKernel {
      if got.tag == 1 { gone(got.badge) }
      return
    }
    let isOwn = got.badge == 0 || got.badge == Channel.clientBadge
    switch got.tag {
    case 1:
      var grant = isOwn ? own : nil
      if !isOwn, case .capability(let g) = slot(got.badge) { grant = g }
      guard let grant else { IPCAttach.refuse(got.token, IPCTag.noSession, &m); return }
      attach(grant, got.token, &m)
    case IPCTag.inline, IPCTag.memory:
      guard !isOwn, case .session(_, let served, let region) = slot(got.badge), let request = served.request else {
        IPCAttach.refuse(got.token, IPCTag.noSession, &m)
        return
      }
      guard let message = IPCAttach.unpack(&m, tag: got.tag, region: region) else {
        IPCAttach.refuse(got.token, IPCTag.malformed, &m)
        return
      }
      do throws(IPCError<Never>) { try request(message, got.token, region) } catch { over(served) }
    default:
      IPCAttach.refuse(got.token, IPCTag.malformed, &m)
    }
  }

  func attach(_ grant: IPCGrant, _ token: consuming ReplyToken, _ m: inout Message) {
    guard let served = grant.next() else {
      if let end = grant.unserved, Handle.isOpen(raw: end) {
        grant.waiting.append(IPCGrant.Waiting(token, m))
      } else {
        IPCAttach.refuse(token, IPCTag.busy, &m)
      }
      return
    }
    guard var opened = IPCAttach.open(&m) else {
      if grant.more == nil { grant.ready = served } else { over(served) }
      IPCAttach.refuse(token, IPCTag.malformed, &m)
      return
    }
    let badge: Handle
    do throws(Status) { badge = try mint(.session(grant, served, opened.region)) } catch {
      Self.unmap(opened.region)
      if grant.more == nil { grant.ready = served } else { over(served) }
      m.count = 0; m.handleCount = 0
      try? Endpoint.reply(token, tag: IPCTag.noSession, &m)
      return
    }
    grant.sessions += 1
    served.sink.open(doorbell: opened.doorbell.take()!, ring: opened.region.base + opened.region.size)
    m[0] = badge.raw; m.count = 1; m.handleCount = 1
    try? Endpoint.reply(token, tag: 0, &m)                     // the client holds the badge; ours closes here
  }

  /// A pair's serving end is served, or refused: those who waited attach now, or hear it.
  func settled(_ grant: IPCGrant) {
    grant.unserved = nil
    let waiting = grant.waiting
    grant.waiting = []
    for w in waiting { if let token = w.token.take() { attach(grant, token, &w.m) } }
  }

  /// A server is over before its session: its requests are refused from now on.
  func over(_ served: IPCServed) {
    guard !served.isClosed else { return }
    served.close()
    ended(served)
  }

  /// A badge's last handle closed.
  func gone(_ badge: UInt64) {
    if badge == Channel.clientBadge {
      own?.held = false
      if let own { settle(own) }
      return
    }
    lock.lock()
    guard let i = index(badge) else { lock.unlock(); return }
    let was = slots[i]
    slots[i] = .free
    if case .free = was {} else { free.append(i) }
    lock.unlock()
    switch was {
    case .free: return
    case .capability(let grant):
      grant.held = false
      settle(grant)
    case .session(let grant, let served, let region):
      served.sink.shut()                                       // nothing writes the ring from here on
      served.dropHeld()                                        // nor its reply half
      Self.unmap(region)
      grant.sessions -= 1
      if grant.more == nil, !served.isClosed, grant.held { grant.ready = served } else { over(served) }
      settle(grant)
    }
  }

  /// Drops what a connection had ready once nothing can attach to it.
  func settle(_ grant: IPCGrant) {
    guard !grant.held, grant.sessions == 0 else { return }
    if let r = grant.ready { grant.ready = nil; over(r) }
    if grant === own { finished() }
  }
}

// MARK: the attach call

/// The service's side of an attach and of a request's words, which every
/// endpoint's server shares.
enum IPCAttach {
  /// The version of the attach call.
  static let version: UInt64 = 3

  struct Opened: ~Copyable {
    let region: IPCRegion
    var doorbell: Handle?
  }

  /// attach: words version, bytes, then the session Memory and the client's
  /// Doorbell (handles). The Memory mapped here, or nil for a call that
  /// can't be one (its handles are still the message's).
  static func open(_ m: inout Message) -> Opened? {
    guard m.count == 4, m.handleCount == 2, m[0] == version, m[1] >= 8192, m[1] <= 4 << 20, m[1] & 4095 == 0 else { return nil }
    let memory = Handle(raw: m[2])
    guard let base = try? Memory.map(shared: memory, length: m[1] + IPCEventRing.bytes, Prot.read | Prot.write) else {
      _ = memory.release()
      return nil
    }
    return Opened(region: IPCRegion(base: base, size: m[1]), doorbell: Handle(raw: m[3]))
  }

  static func refuse(_ token: consuming ReplyToken, _ tag: UInt64, _ m: inout Message) {
    for h in tailHandles(m) { close(raw: h) }
    m.count = 0; m.handleCount = 0
    try? Endpoint.reply(token, tag: tag, &m)
  }

  /// The wire message a call carries: inline, or read from the session Memory. nil for words that can't be one.
  static func unpack(_ m: inout Message, tag: UInt64, region: IPCRegion) -> IPCMessage? {
    let handles = tailHandles(m)
    if tag == IPCTag.inline {
      let n = Int(truncatingIfNeeded: m[0])
      guard m.count > m.handleCount, n >= 0, n <= (m.count - m.handleCount - 1) * 8 else { return nil }
      return IPCMessage(bytes: getBytes(m, at: 1, count: n), handles: handles)
    }
    let offset = m[0] & 0xffff_ffff, length = m[0] >> 32
    guard offset < region.half, length <= region.half - offset else { return nil }
    return IPCMessage(bytes: copyOut(from: region.base + offset, count: Int(length)), handles: handles)    // copied before it is decoded
  }
}
