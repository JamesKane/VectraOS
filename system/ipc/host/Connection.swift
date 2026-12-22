// SPDX-License-Identifier: BSD-3-Clause

/// Writes a message to a channel; its handles move with it.
func send<E: IPCErrorCode>(_ message: IPCMessage, on channel: borrowing Handle, _: E.Type) throws(IPCError<E>) {
  try ipcTransport(E.self) { () throws(Status) in
    try Channel.write(channel, bytes: message.bytes, handles: message.handles)
  }
}

/// Waits for the next message on a channel, until `deadline`.
func receive<E: IPCErrorCode>(on channel: borrowing Handle, deadline: Int64, _: E.Type) throws(IPCError<E>)
  -> IPCMessage
{
  try ipcTransport(E.self) { () throws(Status) in
    while true {
      do throws(Status) {
        let m = try Channel.read(channel)
        return IPCMessage(bytes: m.bytes, handles: m.handles)
      } catch .shouldWait {
        _ = try wait(channel, for: Signals.readable | Signals.peerClosed, deadline: deadline)
      }
    }
  }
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

/// The error an error reply carries: the method's own (positive codes) or
/// the framework's (negative codes, transport status values).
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
  // Code 0 is no code; a positive one must be the method's own.
  if code > 0, let remote = E(code: code) { return .remote(remote) }
  // A negative code is the framework's: a status this side doesn't know is
  // still a failure of the transport (the C side takes it as it is).
  if code < 0 { return .transport(Status(rawValue: code) ?? .internal) }
  return .wire(.invalidValue)
}

/// A channel's id for flow ids: the smaller of its two ends' koids, which
/// both ends see (docs/trace-format.md, "IPC flow ids").
func channelID(_ channel: borrowing Handle) -> UInt64 {
  guard let info = try? channel.info() else { return 0 }
  return min(info.koid, info.relatedKoid)
}

/// The client's end of a protocol: calls, and the events that arrive
/// meanwhile. Generated `<Name>Client` types wrap one.
public struct IPCClientConnection: ~Copyable {
  public let channel: Handle
  let channelID: UInt64
  /// How long a call waits for its reply, in nanoseconds; nil waits until
  /// the server answers or goes. A reply that comes after its call gave up
  /// is dropped.
  public var timeout: Int64? = nil
  /// A call timed out, so its reply may still come.
  var mayHaveLateReply = false
  /// Messages `drainLateReplies` read that are not replies.
  var pending: [IPCMessage] = []

  public init(channel: consuming Handle) {
    channelID = IPC.channelID(channel)
    self.channel = channel
  }

  /// The channel, to speak something else on it.
  public consuming func takeChannel() -> Handle { channel }

  /// Sends a one-way request.
  public func send<E: IPCErrorCode>(_ request: IPCMessage, _: E.Type) throws(IPCError<E>) {
    try IPC.send(request, on: channel, E.self)
  }

  /// Calls: sends `request` with channel_call, which gives it a txid and
  /// waits for the reply that echoes it. Events that arrive meanwhile stay
  /// queued for `nextEvent`. An error reply is thrown. Records the call's
  /// write and its reply's read as one flow, named `trace`.
  public mutating func call<E: IPCErrorCode>(_ request: IPCMessage, _: E.Type, trace: TraceName)
    throws(IPCError<E>) -> IPCMessage
  {
    let sent = Trace.now()
    let requested = (try? request.header())?.ordinal
    drainLateReplies()
    let deadline = timeout.map { Clock.monotonic() + $0 } ?? infiniteDeadline
    let answer: Channel.Message
    do throws(Status) {
      answer = try Channel.call(channel, bytes: request.bytes, handles: request.handles, deadline: deadline)
    } catch {
      if error == .timedOut { mayHaveLateReply = true }
      throw .transport(error)
    }
    let reply = IPCMessage(bytes: answer.bytes, handles: answer.handles)
    let header = try ipcHeader(reply, E.self)
    let flow = flowID(channel: channelID, txid: header.txid)
    if Trace.enabled(.ipc) {
      Trace.flow(flow, trace, .ipc, at: sent)
      Trace.flow(flow, trace, .ipc)
    }
    // The reply is to this request's method (the transport matched the txid).
    guard header.kind == .reply, header.ordinal == requested else {
      reply.closeHandles()
      throw .wire(.unexpectedMessage)
    }
    if header.flags & HeaderFlags.error != 0 { throw errorReply(reply, E.self) }
    return reply
  }

  /// Reads what a timed-out call's reply may have left in the queue: late
  /// replies are dropped (their handles closed), and any events read on the
  /// way are kept for `nextEvent`.
  mutating func drainLateReplies() {
    guard mayHaveLateReply else { return }
    mayHaveLateReply = false
    while let m = try? Channel.read(channel) {
      let message = IPCMessage(bytes: m.bytes, handles: m.handles)
      if let header = try? message.header(), header.kind == .reply {
        message.closeHandles()
      } else {
        pending.append(message)  // an event, or a message nextEvent rejects
      }
    }
  }

  /// The next event to arrive before `deadline`.
  public mutating func nextEvent(deadline: Int64) throws(IPCError<Never>) -> (MessageHeader, IPCMessage) {
    while true {
      let message: IPCMessage
      if pending.isEmpty {
        message = try receive(on: channel, deadline: deadline, Never.self)
      } else {
        message = pending.removeFirst()
      }
      let header = try ipcHeader(message, Never.self)
      switch header.kind {
      case .event: return (header, message)
      case .reply:
        // A reply that came after its call gave up.
        message.closeHandles()
      default:
        message.closeHandles()
        throw .wire(.unexpectedMessage)
      }
    }
  }
}

/// Calls a server answers later (D84): a handler that can't answer yet,
/// such as a read of a stream with nothing in it, holds the call, and the
/// generated server sends no reply for it. The handler answers it later
/// with the method's reply encoder (`_reply_<Protocol>_<method>`) and
/// `send`, on the server's own thread (a dispatcher's `wake`), so the
/// reply never goes to a channel that has closed meanwhile. A client that
/// gave up first drops the late reply.
public final class IPCDeferral: @unchecked Sendable {
  var current: MessageHeader?
  var held = false

  public init() {}

  /// Generated code: the call about to be handled.
  public func serving(_ header: MessageHeader) {
    current = header
    held = false
  }

  /// Generated code, after the handler returned: whether it held the
  /// call, and so whether the reply waits.
  public func deferred() -> Bool {
    defer {
      current = nil
      held = false
    }
    return held
  }

  /// From a handler: the call being handled is answered later. Its header,
  /// to answer it with; nil outside a call.
  public func hold() -> MessageHeader? {
    guard let current else { return nil }
    held = true
    return current
  }
}

/// The server's end of a protocol. Generated `<Name>Server` types wrap one.
public struct IPCServerConnection: ~Copyable {
  public let channel: Handle
  let channelID: UInt64
  /// Where its replies and events go while a dispatcher serves it, which
  /// writes them all in one array; nil: straight to the channel.
  var outbox: IPCOutbox? = nil
  /// Set by a server whose handlers may answer calls later (D84).
  public var deferral: IPCDeferral? = nil

  public init(channel: consuming Handle) {
    channelID = IPC.channelID(channel)
    self.channel = channel
  }

  /// The messages its client has been sent and not read.
  public var unread: Int { (try? Channel.pending(channel)) ?? .max }

  /// Records a call's read, on its flow.
  public func received(_ header: MessageHeader, trace: TraceName) {
    guard header.txid != 0, Trace.enabled(.ipc) else { return }
    Trace.flow(flowID(channel: channelID, txid: header.txid), trace, .ipc)
  }

  /// Sends a call's reply, recording its write on the call's flow.
  public func reply(_ message: IPCMessage, to request: MessageHeader, trace: TraceName) throws(IPCError<Never>) {
    if Trace.enabled(.ipc) { Trace.flow(flowID(channel: channelID, txid: request.txid), trace, .ipc) }
    try send(message)
  }

  /// The next request, or `nil` once the client has closed its end; throws
  /// `timedOut` if none comes before `deadline`.
  public func nextRequest(deadline: Int64 = infiniteDeadline) throws(IPCError<Never>) -> (MessageHeader, IPCMessage)? {
    let message: IPCMessage
    do throws(IPCError<Never>) {
      message = try receive(on: channel, deadline: deadline, Never.self)
    } catch .transport(.peerClosed) {
      return nil
    }
    return (try request(in: message), message)
  }

  /// A request's header; anything else breaks the protocol.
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

  /// Sends a message: a reply or an event. Served by a dispatcher, it
  /// goes in the dispatcher's next array write.
  public func send(_ message: IPCMessage) throws(IPCError<Never>) {
    if let outbox {
      outbox.append(message, to: channel.raw)
    } else {
      try IPC.send(message, on: channel, Never.self)
    }
  }

  /// Answers a call with an error code.
  public func replyError(to request: MessageHeader, code: Int32) throws(IPCError<Never>) {
    let reply = try IPCCodec.encode(
      MessageHeader(txid: request.txid, kind: .reply, flags: HeaderFlags.error, ordinal: request.ordinal),
      inlineSize: errorInlineSize, Never.self
    ) { (e: inout Encoder) throws(WireError) in try e.store(code, at: 0) }
    try send(reply)
  }

  /// Answers a request for a method the server doesn't know: an error reply
  /// for a call, nothing for a one-way request.
  public func unknownMethod(_ header: MessageHeader, _ message: IPCMessage) throws(IPCError<Never>) {
    message.closeHandles()
    if header.txid != 0 { try replyError(to: header, code: Status.notSupported.rawValue) }
  }
}

// How a generated client or server is made, and served, over a channel.

extension IPCClient where Self: ~Copyable {
  public init(channel: consuming Handle) {
    self.init(connection: IPCClientConnection(channel: channel))
  }

  /// A client of what `capability` names: hosted, a channel to it.
  public init(connect capability: consuming Handle) throws(Status) {
    self.init(channel: capability)
  }
}

extension IPCServer where Self: ~Copyable {
  public init(channel: consuming Handle, impl: Impl) {
    self.init(connection: IPCServerConnection(channel: channel), impl: impl)
  }

  /// Serves requests until the client closes its end.
  public mutating func serve() throws(IPCError<Never>) {
    while try handleNext() {}
  }

  /// Serves one request, waiting until `deadline` for it (`timedOut`
  /// if none came); false once the client has closed its end.
  public mutating func handleNext(deadline: Int64 = infiniteDeadline) throws(IPCError<Never>) -> Bool {
    guard let (header, message) = try connection.nextRequest(deadline: deadline) else { return false }
    if try !dispatch(header, message) { try connection.unknownMethod(header, message) }
    return true
  }

  /// Serves one message already read (a dispatcher reads its channels
  /// in arrays).
  public mutating func handle(_ message: IPCMessage) throws(IPCError<Never>) {
    let header = try connection.request(in: message)
    if try !dispatch(header, message) { try connection.unknownMethod(header, message) }
  }
}
