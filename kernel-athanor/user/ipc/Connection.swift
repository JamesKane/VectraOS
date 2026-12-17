// [BM] The transport of IPC over Athanor's endpoints (design 03; the carriage). A client speaks to a service through a SESSION: a Memory it
// made, mapped in both domains, and a badge naming it. A message is a wire message (header and body, up to 64 KiB, and up to three
// handles). Small ones travel inline in the call's 32 words: word 0 the byte count, the bytes in the following words, then the handles. A
// large one is written to the request half of the session Memory and the call carries only its length and where the reply goes. The reply
// likewise: tag 0 inline, tag 1 in the reply half of the Memory (word 0 is its length), tags above 1 a refusal by the service.
// The handles travel as copies, so the sender closes its own once the call is answered.

import Sys

/// The session Memory as mapped in this domain: the request half, then the reply half.
public struct IPCRegion {
  public var base: UInt64
  public var size: UInt64
  public init(base: UInt64, size: UInt64) { self.base = base; self.size = size }
  public var half: UInt64 { size / 2 }
}

enum IPCTag {
  static let inline: UInt64 = 2, memory: UInt64 = 3
  static let replyInline: UInt64 = 0, replyMemory: UInt64 = 1
  /// A service's refusals, as the reply tag.
  static let malformed: UInt64 = 2, noSession: UInt64 = 3, tooBig: UInt64 = 4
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
func tailHandles(_ m: Message) -> [UInt64] {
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

/// A client's side of a session: the badge it calls and the Memory it shares with the service.
public struct IPCSession: ~Copyable {
  public let badge: Handle
  public let region: IPCRegion

  init(badge: consuming Handle, region: IPCRegion) { self.badge = badge; self.region = region }

  /// Attaches to a service: makes the session Memory (`pages` pages, half for requests and half for replies), sends it with the call, and
  /// keeps the badge the service answers with.
  public static func attach(to service: borrowing Handle, pages: UInt64 = 32) throws(Status) -> IPCSession {
    let memory = try Memory.create(pages: pages)
    let size = pages * 4096
    let base = try Memory.map(memory, length: size, Prot.read | Prot.write)
    var m = Message()
    m[0] = 1; m[1] = size; m[2] = memory.raw; m.count = 3; m.handleCount = 1
    let tag = try Endpoint.call(service, tag: 1, &m)
    guard tag == 0, m.count == 1, m.handleCount == 1 else { throw Status.invalid }
    return IPCSession(badge: Handle(raw: m[0]), region: IPCRegion(base: base, size: size))
  }
}

/// The client's end of a protocol. Generated `<Name>Client` types wrap one.
public struct IPCClientConnection: ~Copyable {
  public let session: IPCSession

  public init(session: consuming IPCSession) { self.session = session }

  /// The session, to speak something else on it.
  public consuming func takeSession() -> IPCSession { session }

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
    var m = Message()
    let n = request.bytes.count, h = request.handles.count
    let tag: UInt64
    if n <= (31 - h) * 8 {
      m[0] = UInt64(n)
      let words = putBytes(&m, at: 1, request.bytes)
      appendHandles(&m, used: 1 + words, request.handles)
      tag = IPCTag.inline
    } else {
      guard UInt64(n) <= session.region.half else {
        request.closeHandles()
        throw .wire(.truncated)
      }
      copyIn(request.bytes, to: session.region.base)
      m[0] = 0 | UInt64(n) << 32; m[1] = session.region.half | session.region.half << 32     // where the request is, and where the reply goes
      appendHandles(&m, used: 2, request.handles)
      tag = IPCTag.memory
    }
    let replyTag: UInt64
    do throws(Status) {
      replyTag = try Endpoint.call(session.badge, tag: tag, &m)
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
      guard UInt64(n) <= session.region.half else { for h in handles { close(raw: h) }; throw .wire(.truncated) }
      return IPCMessage(bytes: copyOut(from: session.region.base + session.region.half, count: n), handles: handles)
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

  public init() {}

  public func serving(_ header: MessageHeader) {
    current = header
    held = false
  }

  public func deferred() -> Bool {
    defer {
      current = nil
      held = false
    }
    return held
  }

  public func hold() -> MessageHeader? {
    guard let current else { return nil }
    held = true
    return current
  }
}

// MARK: the server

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

  public init() {}

  public mutating func begin(_ token: consuming ReplyToken, region: IPCRegion) {
    box.token = consume token
    self.region = region
  }

  /// The request is over: a token still held (the handler did not answer, and did not defer) is dropped, which tells the caller.
  public func end() { box.token = nil }

  public func received(_ header: MessageHeader, trace: TraceName) {}

  /// Sends a call's reply (the token is spent).
  public func reply(_ message: IPCMessage, to request: MessageHeader, trace: TraceName) throws(IPCError<Never>) {
    try answer(message)
  }

  /// Sends an event: none can go yet (the client's signal comes with the attach).
  public func send(_ message: IPCMessage) throws(IPCError<Never>) {
    message.closeHandles()
    throw .transport(.unsupported)
  }

  /// Answers the request being served with `message` (a reply, or the empty answer a one-way request gets).
  public func answer(_ message: IPCMessage) throws(IPCError<Never>) {
    guard let token = box.token.take() else {
      message.closeHandles()
      throw .transport(.badHandle)
    }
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
  /// Events (a server's unasked messages) wait for the signal the attach will carry; none arrive yet.
  public mutating func nextEvent(deadline: Int64) throws(IPCError<Never>) -> (MessageHeader, IPCMessage) {
    throw .transport(.unsupported)
  }
}
