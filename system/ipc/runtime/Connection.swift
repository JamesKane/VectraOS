// SPDX-License-Identifier: BSD-3-Clause

// The transport of IPC over Athanor's endpoints (design 03; the carriage). A client speaks to a service through a SESSION: a Memory it
// made, mapped in both domains, and a badge naming it. A message is a wire message (header and body, up to 64 KiB, and up to three
// handles). Small ones travel inline in the call's 32 words: word 0 the byte count, the bytes in the following words, then the handles. A
// large one is written to the request half of the session Memory and the call carries only its length and where the reply goes. The reply
// likewise: tag 0 inline, tag 1 in the reply half of the Memory (word 0 is its length), tags above 1 a refusal by the service.
// The handles travel as copies, so the sender closes its own once the call is answered.

import Sys

/// The session Memory as mapped in this domain: the request half, then the reply half, then the event ring (`IPCEventRing.bytes`, not counted in `size`).
public struct IPCRegion {
  public var base: UInt64
  public var size: UInt64
  public init(base: UInt64, size: UInt64) { self.base = base; self.size = size }
  public var half: UInt64 { size / 2 }
}

func setLength(_ address: UInt64, _ n: UInt32) { unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(address))!.pointee = n }

/// The event ring at the end of a session Memory: the service is its one producer (under its lock) and the client its one consumer. Word 0 is
/// the producer's byte count so far, word 1 the consumer's; records of a u32 length and the bytes, padded to 8, never wrapping (a record that would
/// cross the end is preceded by a zero length that says "go to the start"). The producer raises bit 0 of the client's Signal after a push.
enum IPCEventRing {
  static let bytes: UInt64 = 16384
  static let header: UInt64 = 64
  static var capacity: UInt64 { bytes - header }

  /// Appends `message` at the ring `base`; false if there is no room.
  static func push(_ message: [UInt8], at base: UInt64) -> Bool {
    let need = (UInt64(message.count) + 4 + 7) & ~7
    guard need + 8 <= capacity else { return false }
    let tail = load64(base), head = load64(base + 8)
    var at = tail % capacity
    let used = tail - head
    var skip: UInt64 = 0
    if at + need > capacity { skip = capacity - at; at = 0 }              // a record never wraps
    guard used + skip + need <= capacity else { return false }
    if skip != 0 { setLength(base + header + tail % capacity, 0) }
    setLength(base + header + at, UInt32(message.count))
    copyIn(message, to: base + header + at + 4)
    ath_dma_barrier(); store64(base, tail + skip + need)
    return true
  }

  /// The records in the ring, none taken: the consumer's to ask.
  static func count(at base: UInt64) -> Int {
    let tail = load64(base)
    var head = load64(base + 8), n = 0
    ath_dma_barrier()
    while head != tail {
      let at = head % capacity, length = load32(base + header + at)
      if length == 0 { head += capacity - at; continue }
      head += (length + 4 + 7) & ~7
      n += 1
    }
    return n
  }

  /// Takes the oldest record, nil if there is none.
  static func pop(at base: UInt64) -> [UInt8]? {
    while true {
      let tail = load64(base), head = load64(base + 8)
      guard head != tail else { return nil }
      let at = head % capacity
      ath_dma_barrier()
      let n = load32(base + header + at)
      if n == 0 { store64(base + 8, head + (capacity - at)); continue }          // the skip marker
      let bytes = copyOut(from: base + header + at + 4, count: Int(n))
      store64(base + 8, head + ((n + 4 + 7) & ~7))
      return bytes
    }
  }
}

enum IPCTag {
  static let inline: UInt64 = 2, memory: UInt64 = 3
  static let replyInline: UInt64 = 0, replyMemory: UInt64 = 1
  /// A service's refusals, as the reply tag.
  static let malformed: UInt64 = 2, noSession: UInt64 = 3, tooBig: UInt64 = 4, busy: UInt64 = 5
}

// MARK: bytes and words

func putBytes(_ m: inout Message, at index: Int, _ bytes: [UInt8]) -> Int {
  let words = (bytes.count + 7) / 8
  var w = 0
  while w < words {
    var v: UInt64 = 0
    var b = 0
    while b < 8, w * 8 + b < bytes.count { v |= UInt64(bytes[w * 8 + b]) << UInt64(b * 8); b += 1 }
    m[index + w] = v
    w += 1
  }
  return words
}

func getBytes(_ m: Message, at index: Int, count: Int) -> [UInt8] {
  var out = [UInt8](repeating: 0, count: count)
  var i = 0
  while i < count { out[i] = UInt8(truncatingIfNeeded: m[index + i / 8] >> UInt64((i % 8) * 8)); i += 1 }
  return out
}

func copyIn(_ bytes: [UInt8], to address: UInt64) {
  guard !bytes.isEmpty, let dest = unsafe UnsafeMutableRawPointer(bitPattern: UInt(address)) else { return }
  unsafe bytes.withUnsafeBytes { source in unsafe dest.copyMemory(from: source.baseAddress!, byteCount: bytes.count) }
}

func copyOut(from address: UInt64, count: Int) -> [UInt8] {
  guard count > 0, let source = unsafe UnsafeRawPointer(bitPattern: UInt(address)) else { return [] }
  return unsafe [UInt8](unsafeUninitializedCapacity: count) { out, initialized in
    unsafe UnsafeMutableRawPointer(out.baseAddress!).copyMemory(from: source, byteCount: count)
    initialized = count
  }
}

/// The handles at the end of a received message.
public func tailHandles(_ m: Message) -> [RawHandle] {
  var out: [UInt64] = []
  var i = m.count - m.handleCount
  while i < m.count { out.append(m[i]); i += 1 }
  return out
}

/// Puts `handles` at the end of the message `m` (after `used` words).
func appendHandles(_ m: inout Message, used: Int, _ handles: [UInt64]) {
  var i = 0
  while i < handles.count { m[used + i] = handles[i]; i += 1 }
  m.count = used + handles.count
  m.handleCount = handles.count
}

/// Fills `m` with `message` for the request or reply direction: inline when it fits, else in `region` at `offset`. Returns true if inline.
func pack(_ message: IPCMessage, into m: inout Message, region: IPCRegion?, offset: UInt64) -> Bool? {
  let n = message.bytes.count
  let h = message.handles.count
  if n <= (31 - h) * 8 {
    m[0] = UInt64(n)
    let words = putBytes(&m, at: 1, message.bytes)
    appendHandles(&m, used: 1 + words, message.handles)
    return true
  }
  guard let region, UInt64(n) <= region.half else { return nil }
  copyIn(message.bytes, to: region.base + offset)
  m[0] = UInt64(n)
  appendHandles(&m, used: 1, message.handles)
  return false
}

// MARK: errors

/// The error an error reply carries: the method's own (positive codes) or the framework's (negative codes, the transport's statuses).
func errorReply<E: IPCErrorCode>(_ reply: IPCMessage, _: E.Type) -> IPCError<E> {
  let code: Int32
  do {
    code = try IPCCodec.decode(reply, inlineSize: errorInlineSize, E.self) { (d: inout Decoder) throws(WireError) in
      let code = try d.load(Int32.self, at: 0)
      try d.checkPadding(at: 4, count: 4)
      return code
    }
  } catch {
    return error
  }
  if code > 0, let remote = E(code: code) { return .remote(remote) }
  if code < 0 { return .transport(Status(rawValue: UInt32(truncatingIfNeeded: -Int64(code))) ?? .other) }
  return .wire(.invalidValue)
}

/// A message's header; a message that fails keeps no handles.
func ipcHeader<E: IPCErrorCode>(_ message: IPCMessage, _: E.Type) throws(IPCError<E>) -> MessageHeader {
  do {
    return try message.header()
  } catch {
    message.closeHandles()
    throw .wire(error)
  }
}

// MARK: the client

/// What a client connection holds: the capability it was made with until its
/// first call attaches it, then the session's badge, its Memory and the Signal
/// the service rings.
final class IPCAttachment {
  var badge: Handle
  var region = IPCRegion(base: 0, size: 0)
  var signal = Handle(raw: 0)
  /// The service let go of the Doorbell: it ended, or the session did.
  var gone = false
  var attached: Bool { region.base != 0 }
  var ring: UInt64 { region.base + region.size }

  init(_ badge: consuming Handle) { self.badge = badge }

  /// The session ends with its owner: the Memory unmaps (the badge and Signal
  /// close with their fields, and the service is told by BADGE_GONE).
  deinit { if attached { IPCConnections.unmap(region) } }

  /// The badge taken out; the attachment is spent.
  func takeBadge() -> Handle {
    var out = Handle(raw: 0)
    swap(&out, &badge)
    return out
  }

  func takeSignal() -> Handle {
    var out = Handle(raw: 0)
    swap(&out, &signal)
    return out
  }

  /// Makes the session Memory (`pages` pages, half for requests and half for
  /// replies), sends it with a Doorbell on a Signal of its own, and keeps the
  /// badge the service answers with. The capability is closed then.
  func attach(pages: UInt64 = 32, borrowed: Bool = false, deadline: UInt64 = 0) throws(Status) {
    guard !attached else { return }
    let size = pages * 4096
    let memory = try Memory.create(pages: pages + IPCEventRing.bytes / 4096)
    let signal = try Signal.create()
    let doorbell = try Doorbell.create(signal: signal, ring: IPCSession.readable, gone: IPCSession.ended)
    let made = IPCRegion(base: try Memory.map(memory, length: size + IPCEventRing.bytes, Prot.read | Prot.write), size: size)
    var m = Message()
    m[0] = IPCAttach.version; m[1] = size; m[2] = memory.raw; m[3] = doorbell.raw; m.count = 4; m.handleCount = 2
    var failure: Status? = nil
    do throws(Status) {
      let tag = try Endpoint.call(badge, tag: 1, &m, deadline: deadline)
      if tag == IPCTag.noSession { failure = .stale }           // a session's badge from another process, or a former service's
      else if tag == IPCTag.busy { failure = .busy }
      else if tag != 0 || m.count != 1 || m.handleCount != 1 { failure = .invalid }
    } catch { failure = error }
    if let failure {
      IPCConnections.unmap(made)
      throw failure
    }
    let capability = takeBadge()
    if borrowed { _ = capability.release() } else { _ = consume capability }
    badge = Handle(raw: m[0])
    region = made
    self.signal = signal
  }
}

/// The sessions whose badges `takeChannel` gave out, by the badge: a client
/// made with one in this process goes on with the session it had.
struct IPCHandedOff {
  let badge: RawHandle
  let region: IPCRegion
  let signal: RawHandle
  let gone: Bool
}

let ipcHandedOff = Locked<[IPCHandedOff]>([])

/// A client's side of a session: the badge it calls and the Memory it shares with the service.
public struct IPCSession: ~Copyable {
  let state: IPCAttachment

  /// The Signal's bits: the event ring has something new, and the session has ended.
  public static var readable: UInt64 { 1 }
  public static var ended: UInt64 { 2 }

  /// The Signal the service raises after writing an event, and that is raised when the service goes.
  public var signal: Handle { _read { yield state.signal } }

  init(_ state: IPCAttachment) { self.state = state }

  /// Attaches to a service now.
  public static func attach(to service: borrowing Handle, pages: UInt64 = 32) throws(Status) -> IPCSession {
    let state = IPCAttachment(Handle(raw: 0))
    let borrowed = service.raw
    state.badge = Handle(raw: borrowed)                         // the caller's until the attach puts the session's in its place
    var failure: Status? = nil
    do throws(Status) { try state.attach(pages: pages, borrowed: true) } catch { failure = error }
    if let failure { _ = state.takeBadge().release(); throw failure }
    return IPCSession(state)
  }
}

/// The client's end of a protocol. Generated `<Name>Client` types wrap one.
///
/// Made from a capability (`init(channel:)`), it attaches at its first call,
/// whose failure says the service could not be reached, as a call to one that
/// has gone does.
public struct IPCClientConnection: ~Copyable {
  let state: IPCAttachment
  /// How long a call waits for the service to take it, in nanoseconds; nil
  /// waits until it does or goes. One that isn't taken in time fails as
  /// `timedOut` and never runs; one that is waits for its answer.
  public var timeout: Int64? = nil

  /// `timeout` from now, as the kernel takes it.
  var deadline: UInt64 {
    guard let timeout else { return 0 }
    let (at, over) = Clock.monotonic().addingReportingOverflow(max(timeout, 0))
    return over ? 0 : UInt64(at)
  }

  public init(session: consuming IPCSession) { state = session.state }

  /// A connection on what `channel` names: a service, a node of one, or the
  /// client end of a pair. The badge of a session `takeChannel` gave out in
  /// this process goes on with that session.
  public init(channel: consuming Handle) {
    let raw = channel.raw
    state = IPCAttachment(channel)
    let resumed = ipcHandedOff.withLock { all -> IPCHandedOff? in
      guard let i = all.firstIndex(where: { $0.badge == raw }) else { return nil }
      return all.remove(at: i)
    }
    if let resumed {
      state.region = resumed.region
      state.signal = Handle(raw: resumed.signal)
      state.gone = resumed.gone
    }
  }

  /// The capability, or once attached the session's badge, to move to another
  /// connection. The session goes on in this process only.
  public consuming func takeChannel() -> Handle {
    let badge = state.takeBadge()
    guard state.attached else { return badge }
    let kept = IPCHandedOff(badge: badge.raw, region: state.region, signal: state.takeSignal().release(), gone: state.gone)
    state.region = IPCRegion(base: 0, size: 0)
    let lost = ipcHandedOff.withLock { all -> [IPCHandedOff] in
      // Those whose badge was closed, or sent away, have no one to go on with them.
      var lost: [IPCHandedOff] = []
      var i = 0
      while i < all.count { if Handle.isOpen(raw: all[i].badge) { i += 1 } else { lost.append(all.remove(at: i)) } }
      all.append(kept)
      return lost
    }
    for l in lost { IPCConnections.unmap(l.region); close(raw: l.signal) }
    return badge
  }

  /// Attaches now, if no call has yet.
  public func attach() throws(Status) { try state.attach(deadline: deadline) }

  /// The session, attached or not, to speak something else on it.
  public consuming func takeSession() -> IPCSession { IPCSession(state) }

  /// The events that have come and not been read.
  public var unread: Int { state.attached ? IPCEventRing.count(at: state.ring) : 0 }

  /// Whether the service has ended, or the session has: the kernel has said so on `signal`. False before the first call,
  /// and may be out of date as it is read; true stays so.
  public var ended: Bool {
    guard state.attached else { return state.gone }
    if !state.gone, (try? Signal.wait(state.signal, mask: IPCSession.ended, deadline: 1)) != nil { state.gone = true }
    return state.gone
  }

  /// The Signal that has `IPCSession.readable` raised when an event comes and `IPCSession.ended` when the service goes; `attach` first.
  public var signal: Handle { _read { yield state.signal } }

  /// Sends a one-way request: the service answers it empty at once.
  public func send<E: IPCErrorCode>(_ request: IPCMessage, _: E.Type) throws(IPCError<E>) {
    _ = try transact(request, E.self)
  }

  /// Calls: sends `request` and waits for the reply. An error reply is thrown. The flow is recorded under `trace` (a no-op until the
  /// trace writer is in).
  public func call<E: IPCErrorCode>(_ request: IPCMessage, _: E.Type, trace: TraceName) throws(IPCError<E>) -> IPCMessage {
    var twoWay = request
    if twoWay.bytes.count >= MessageHeader.size { twoWay.bytes[0] = 1 }                       // a call: its transaction id is not 0 (a session has one call in flight)
    let reply = try transact(twoWay, E.self)
    let header = try ipcHeader(reply, E.self)
    guard header.kind == .reply else {
      reply.closeHandles()
      throw .wire(.unexpectedMessage)
    }
    if header.flags & HeaderFlags.error != 0 { throw errorReply(reply, E.self) }
    return reply
  }

  func transact<E: IPCErrorCode>(_ request: IPCMessage, _: E.Type) throws(IPCError<E>) -> IPCMessage {
    let deadline = self.deadline
    do throws(Status) { try state.attach(deadline: deadline) } catch {
      request.closeHandles()
      throw .transport(error)
    }
    var m = Message()
    let n = request.bytes.count, h = request.handles.count
    let tag: UInt64
    if n <= (31 - h) * 8 {
      m[0] = UInt64(n)
      let words = putBytes(&m, at: 1, request.bytes)
      appendHandles(&m, used: 1 + words, request.handles)
      tag = IPCTag.inline
    } else {
      guard UInt64(n) <= state.region.half else {
        request.closeHandles()
        throw .wire(.truncated)
      }
      copyIn(request.bytes, to: state.region.base)
      m[0] = 0 | UInt64(n) << 32; m[1] = state.region.half | state.region.half << 32     // where the request is, and where the reply goes
      appendHandles(&m, used: 2, request.handles)
      tag = IPCTag.memory
    }
    let replyTag: UInt64
    do throws(Status) {
      replyTag = try Endpoint.call(state.badge, tag: tag, &m, deadline: deadline)
    } catch {
      request.closeHandles()                                           // the copies the kernel made are the service's; ours go
      throw .transport(error)
    }
    request.closeHandles()
    switch replyTag {
    case IPCTag.replyInline:
      let n = Int(m[0])
      let handles = tailHandles(m)
      guard n <= (m.count - m.handleCount - 1) * 8 else { for h in handles { close(raw: h) }; throw .wire(.truncated) }
      return IPCMessage(bytes: getBytes(m, at: 1, count: n), handles: handles)
    case IPCTag.replyMemory:
      let n = Int(m[0])
      let handles = tailHandles(m)
      guard UInt64(n) <= state.region.half else { for h in handles { close(raw: h) }; throw .wire(.truncated) }
      return IPCMessage(bytes: copyOut(from: state.region.base + state.region.half, count: n), handles: handles)
    case IPCTag.noSession:
      throw .transport(.stale)                                         // the service's session ended: a restarted service refuses the old one's
    default:
      throw .transport(.invalid)
    }
  }
}

// MARK: deferral (a handler that answers later)

/// Calls a server answers later: a handler that can't answer yet holds the call, and the generated server sends no reply for it. The
/// handler answers it later with the method's reply encoder and `IPCServerConnection.answer`.
public final class IPCDeferral {
  var current: MessageHeader?
  var held = false
  /// The header of the call just held, until `IPCServerConnection.end` parks its token.
  var pending: MessageHeader?
  let lock = Lock()
  /// Calls held and not yet answered, oldest first.
  public var parked: [IPCParked] = []

  public init() {}

  public func serving(_ header: MessageHeader) {
    current = header
    held = false
  }

  public func deferred() -> Bool {
    let was = held
    if was { pending = current }
    current = nil
    held = false
    return was
  }

  /// The oldest call held for `session`, taken out (nil if none).
  public func take(session: UInt64) -> IPCParked? {
    lock.lock(); defer { lock.unlock() }
    var i = 0
    while i < parked.count { if parked[i].session == session { return parked.remove(at: i) }; i += 1 }
    return nil
  }

  /// The call held for `session` that came with `txid`, taken out (nil if none, or it was dropped).
  public func take(session: UInt64, txid: UInt32) -> IPCParked? {
    lock.lock(); defer { lock.unlock() }
    var i = 0
    while i < parked.count { if parked[i].session == session, parked[i].header.txid == txid { return parked.remove(at: i) }; i += 1 }
    return nil
  }

  /// Every call held goes (their tokens close).
  public func dropAll() {
    lock.lock(); defer { lock.unlock() }
    parked.removeAll()
  }

  /// Whether a call is held for `session`.
  public func holds(session: UInt64) -> Bool {
    lock.lock(); defer { lock.unlock() }
    for p in parked where p.session == session { return true }
    return false
  }

  /// The session ended: its held calls go (their tokens close).
  public func drop(session: UInt64) {
    lock.lock(); defer { lock.unlock() }
    var i = 0
    while i < parked.count { if parked[i].session == session { parked.remove(at: i) } else { i += 1 } }
  }

  public func hold() -> MessageHeader? {
    guard let current else { return nil }
    held = true
    return current
  }
}

// MARK: the server

/// A session's event ring as the service writes it: one producer at a time, and nothing after the session ends.
public final class IPCEventSink: @unchecked Sendable {
  enum Result { case ok, full, closed }
  /// Events sent before the client attached, which its session begins with.
  static let early = 64
  let lock = Lock()
  var doorbell: Handle? = nil
  var ring: UInt64 = 0
  var waiting: [[UInt8]] = []
  var closed = false
  /// Where each event the client may not have read yet ends, as the ring counts bytes.
  var ends: [UInt64] = []
  init() {}

  func push(_ bytes: [UInt8]) -> Result {
    lock.lock(); defer { lock.unlock() }
    guard !closed else { return .closed }
    guard ring != 0 else {
      guard waiting.count < Self.early else { return .full }
      waiting.append(bytes)
      return .ok
    }
    return write(bytes)
  }

  func write(_ bytes: [UInt8]) -> Result {
    guard IPCEventRing.push(bytes, at: ring) else { return .full }
    prune()
    ends.append(load64(ring))
    if doorbell != nil { try? Doorbell.ring(doorbell!) }
    return .ok
  }

  func prune() {
    let head = load64(ring + 8)
    var n = 0
    while n < ends.count, ends[n] <= head { n += 1 }
    if n > 0 { ends.removeFirst(n) }
  }

  /// The events sent and not yet read.
  var unread: Int {
    lock.lock(); defer { lock.unlock() }
    if ring == 0 { return waiting.count }
    prune()
    return ends.count
  }

  /// A session's ring, and the Doorbell its client hears of events by.
  func open(doorbell d: consuming Handle, ring r: UInt64) {
    lock.lock(); defer { lock.unlock() }
    doorbell = consume d
    ring = r
    for e in waiting { _ = write(e) }
    waiting = []
  }

  /// The session is over: events wait for the next, if the server goes on.
  func shut() { lock.lock(); doorbell = nil; ring = 0; ends = []; lock.unlock() }

  /// Ends the sink: no event is written after this returns, and the client is told (its Doorbell closes).
  func close() { lock.lock(); closed = true; doorbell = nil; ring = 0; waiting = []; ends = []; lock.unlock() }
}

/// A generated server: what a service drives.
public protocol IPCServing: ~Copyable {
  var connection: IPCServerConnection { get set }
  /// Serves one request, answering it with `token`.
  mutating func handle(_ message: IPCMessage, token: consuming ReplyToken, region: IPCRegion) throws(IPCError<Never>)
}

/// The server's end of a protocol, for the request it is serving. Generated `<Name>Server` types wrap one.
final class IPCReplyBox { var token: ReplyToken? }

public struct IPCServerConnection: ~Copyable {
  let box = IPCReplyBox()
  var region = IPCRegion(base: 0, size: 0)
  public var deferral: IPCDeferral? = nil
  /// Where this connection's events go (a session's; nil on the connection that serves requests).
  var sink: IPCEventSink? = nil
  /// The serving end it was made with, until a dispatcher takes it.
  var endpoint: Handle? = nil

  public init() {}

  /// A connection served on `channel`, the serving end of a pair (`Channel.create`) or a service's endpoint, once a dispatcher has it (`add`).
  public init(channel: consuming Handle) { endpoint = .some(channel) }

  /// The events its client has been sent and not read.
  public var unread: Int { sink?.unread ?? 0 }

  public mutating func begin(_ token: consuming ReplyToken, region: IPCRegion) {
    box.token = consume token
    self.region = region
  }

  /// The request is over: a token still held (the handler did not answer, and did not defer) is dropped, which tells the caller.
  public func end() {
    if let d = deferral, let header = d.pending, let token = box.token.take() {
      d.lock.lock()
      d.parked.append(IPCParked(session: sink == nil ? ipcCurrent.session : 0, header: header, token: token, region: region))
      d.lock.unlock()
    } else {
      box.token = nil
    }
    deferral?.pending = nil
  }

  public func received(_ header: MessageHeader, trace: TraceName) {}

  /// Sends a call's reply (the token is spent).
  public func reply(_ message: IPCMessage, to request: MessageHeader, trace: TraceName) throws(IPCError<Never>) {
    try answer(message)
  }

  /// Sends an event to the client: written to the event ring and the client's Signal raised. `.busy` if the ring is full. A reply (the
  /// method's encoder made it) answers the call it names, which a handler held.
  public func send(_ message: IPCMessage) throws(IPCError<Never>) {
    if let header = try? message.header(), header.kind == .reply {
      guard let held = deferral?.take(session: 0, txid: header.txid) else { message.closeHandles(); throw .transport(.badHandle) }
      try held.answer(message)
      return
    }
    message.closeHandles()
    guard let sink, message.handles.isEmpty else { throw .transport(.unsupported) }
    switch sink.push(message.bytes) {
    case .ok: return
    case .full: throw .transport(.busy)
    case .closed: throw .transport(.revoked)
    }
  }

  /// Answers the request being served with `message` (a reply, or the empty answer a one-way request gets).
  public func answer(_ message: IPCMessage) throws(IPCError<Never>) {
    guard let token = box.token.take() else {
      message.closeHandles()
      throw .transport(.badHandle)
    }
    try sendReply(message, token: token, region: region)
  }

  /// The next request's header; anything else breaks the protocol.
  public func request(in message: IPCMessage) throws(IPCError<Never>) -> MessageHeader {
    let header = try ipcHeader(message, Never.self)
    guard header.kind == .request else {
      message.closeHandles()
      throw .wire(.unexpectedMessage)
    }
    return header
  }

  /// Checks that a request is a call (`twoWay`) or one-way, as its method is.
  public func expect(_ header: MessageHeader, twoWay: Bool, _ message: IPCMessage) throws(IPCError<Never>) {
    guard (header.txid != 0) == twoWay else {
      message.closeHandles()
      throw .wire(.unexpectedMessage)
    }
  }

  /// Answers a call with an error code.
  public func replyError(to request: MessageHeader, code: Int32) throws(IPCError<Never>) {
    let reply = try IPCCodec.encode(
      MessageHeader(txid: request.txid, kind: .reply, flags: HeaderFlags.error, ordinal: request.ordinal),
      inlineSize: errorInlineSize, Never.self
    ) { (e: inout Encoder) throws(WireError) in try e.store(code, at: 0) }
    try answer(reply)
  }

  /// Answers a request for a method the server doesn't know: an error reply for a call, an empty answer for a one-way request.
  public func unknownMethod(_ header: MessageHeader, _ message: IPCMessage) throws(IPCError<Never>) {
    message.closeHandles()
    if header.txid != 0 { try replyError(to: header, code: -Int32(Status.unsupported.rawValue)) }
  }
}

/// A deadline that never comes (the generated code's default).
public let infiniteDeadline: Int64 = .max

extension IPCClientConnection {
  /// The next event the service sent, waiting until `deadline` (monotonic ns) for one; `.timedOut` if none came.
  public mutating func nextEvent(deadline: Int64) throws(IPCError<Never>) -> (MessageHeader, IPCMessage) {
    do throws(Status) { try state.attach() } catch { throw .transport(error) }
    while true {
      if let bytes = IPCEventRing.pop(at: state.ring) {
        let message = IPCMessage(bytes: bytes, handles: [])
        let header = try ipcHeader(message, Never.self)
        guard header.kind == .event else { throw .wire(.unexpectedMessage) }
        return (header, message)
      }
      if state.gone { throw .transport(.revoked) }                                        // the service went, and what it sent has been read
      do throws(Status) {
        let bits = try Signal.wait(state.signal, mask: IPCSession.readable | IPCSession.ended, deadline: deadline == infiniteDeadline ? 0 : UInt64(max(deadline, 2)))
        if bits & IPCSession.ended != 0 { state.gone = true }
      } catch { throw .transport(error) }
    }
  }
}

/// A call a handler held (`IPCDeferral.hold`): its header, the session it came on and the token to answer it with, whenever that is.
public final class IPCParked {
  public let session: UInt64
  public let header: MessageHeader
  var token: ReplyToken?
  let region: IPCRegion
  init(session: UInt64, header: MessageHeader, token: consuming ReplyToken, region: IPCRegion) {
    self.session = session; self.header = header; self.token = consume token; self.region = region
  }

  /// Answers the call with `message` (a reply the method's `_reply_` encoder made).
  public func answer(_ message: IPCMessage) throws(IPCError<Never>) {
    guard let token = token.take() else { message.closeHandles(); throw .transport(.badHandle) }
    try sendReply(message, token: token, region: region)
  }
}

/// Packs `message` for the session `region` and replies with `token`.
func sendReply(_ message: IPCMessage, token: consuming ReplyToken, region: IPCRegion) throws(IPCError<Never>) {
  var m = Message()
  guard let inline = pack(message, into: &m, region: region, offset: region.half) else {
    message.closeHandles()
    try? Endpoint.reply(token, tag: IPCTag.tooBig, &m)
    throw .wire(.truncated)
  }
  do throws(Status) {
    try Endpoint.reply(token, tag: inline ? IPCTag.replyInline : IPCTag.replyMemory, &m)
  } catch {
    message.closeHandles()
    throw .transport(error)
  }
  message.closeHandles()
}

// MARK: generated clients and servers, over sessions

extension IPCClient where Self: ~Copyable {
  public init(session: consuming IPCSession) {
    self.init(connection: IPCClientConnection(session: session))
  }

  /// A client of what `channel` names, which attaches at its first call.
  public init(channel: consuming Handle) { self.init(connection: IPCClientConnection(channel: channel)) }

  /// A client of what `capability` names (a service, or a node of one): a session of its own on it.
  public init(connect capability: consuming Handle) throws(Status) {
    self.init(session: try IPCSession.attach(to: capability))
  }
}

extension IPCServer where Self: ~Copyable {
  public init(impl: Impl) { self.init(connection: IPCServerConnection(), impl: impl) }

  /// A server for `channel`, a pair's serving end or a service's endpoint, to give a dispatcher.
  public init(channel: consuming Handle, impl: Impl) { self.init(connection: IPCServerConnection(channel: channel), impl: impl) }

  /// Serves one request (read from the session `region`, or inline), answering it with `token`. A one-way request is answered empty at once.
  public mutating func handle(_ message: IPCMessage, token: consuming ReplyToken, region: IPCRegion) throws(IPCError<Never>) {
    connection.begin(token, region: region)
    do throws(IPCError<Never>) {
      let header = try connection.request(in: message)
      if header.txid == 0 { try connection.answer(IPCMessage(bytes: [], handles: [])) }
      if try !dispatch(header, message) { try connection.unknownMethod(header, message) }
    } catch {
      connection.end()                                                 // a request that failed drops its token, which tells the caller
      throw error
    }
    connection.end()
  }
}
