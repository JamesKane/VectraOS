// SPDX-License-Identifier: BSD-3-Clause

// Checks from the component review of system/ipc (wave 5 of docs/review.md):
// what a receiver does with a message it rejects, a held call's state, and
// whether one busy channel keeps the dispatcher from the others.

@testable import Echo
@testable import IPC
import Testing

/// A header the wire format rejects (version 9), with a body's worth of bytes.
func badHeaderBytes(kind: UInt8) -> [UInt8] {
  var bytes = [UInt8](repeating: 0, count: 16)
  bytes[4] = kind
  bytes[5] = 9
  return bytes
}

/// Whether `peer`'s other end is gone: its end of a channel reads PEER_CLOSED.
func isClosedAtOtherEnd(_ peer: borrowing Handle) -> Bool {
  var status: Status?
  do throws(Status) { _ = try Channel.read(peer) } catch { status = error }
  return status == .peerClosed
}

/// A message with a handle that a receiver rejects must not keep the handle:
/// the receiver closes what it was sent (every other rejection does).
@Test func aServerClosesTheHandlesOfARequestWithABadHeader() throws {
  let ends = try Channel.create()
  let server = IPCServerConnection(channel: ends.b)
  let carried = try Channel.create()  // `carried.b` goes in the message; `carried.a` sees it close
  try Channel.write(ends.a, bytes: badHeaderBytes(kind: 1), handles: [carried.b.release()])
  var wireError: WireError?
  do throws(IPCError<Never>) { _ = try server.nextRequest() } catch {
    if case .wire(let e) = error { wireError = e }
  }
  #expect(wireError == .unsupportedVersion)
  let closed = isClosedAtOtherEnd(carried.a)
  #expect(closed, "the rejected request's handle is still open in the server")
}

@Test func aClientClosesTheHandlesOfAnEventWithABadHeader() throws {
  let ends = try Channel.create()
  var client = IPCClientConnection(channel: ends.a)
  let carried = try Channel.create()
  try Channel.write(ends.b, bytes: badHeaderBytes(kind: 3), handles: [carried.b.release()])
  var wireError: WireError?
  do throws(IPCError<Never>) { _ = try client.nextEvent(deadline: Clock.monotonic() + 1_000_000_000) } catch {
    if case .wire(let e) = error { wireError = e }
  }
  #expect(wireError == .unsupportedVersion)
  let closed = isClosedAtOtherEnd(carried.a)
  #expect(closed, "the rejected event's handle is still open in the client")
}

/// A call a handler failed is over: `hold()` outside a call is nil (Node's
/// wake paths ask it to tell a call from a wakeup), whichever way the last
/// call ended.
@Test func aCallAnsweredWithAnErrorLeavesNothingHeld() async throws {
  let deferral = IPCDeferral()
  let ends = try Channel.create()
  let raw = ends.b.release()
  let served = Task.detached { () -> Bool in
    var server = TestIPC.EchoServer(channel: Handle(raw: raw), impl: EchoImpl())
    server.connection.deferral = deferral
    do throws(IPCError<Never>) { try server.serve() } catch { return false }
    return true
  }
  var client = TestIPC.EchoClient(channel: ends.a)
  var remote: EchoError?
  do throws(IPCError<EchoError>) { _ = try client.say("long", times: 100) } catch {
    if case .remote(let e) = error { remote = e }
  }
  #expect(remote == .tooLong)
  _ = consume client  // closes the channel: the server's loop ends
  #expect(await served.value)
  #expect(deferral.hold() == nil, "hold() outside a call returned the header of the call that failed")
}

/// One thread serves many channels, and a channel that never runs dry must
/// not keep the others (or `stop`) waiting for it: B's request, written
/// while A is being drained, is served before A's flood ends.
final class Flood: @unchecked Sendable {
  var served = 0  // A's requests served so far (the dispatcher's thread only)
  var bServedAfter = -1  // how many of A's had been served when B's was
  var aClient: UInt32 = 0
  var bClient: UInt32 = 0
  let total = 1000
}

struct Flooder: TestIPC.EchoHandler {
  var echo = EchoImpl()
  let flood: Flood

  /// A sends one more request to itself each time, and B's the first time.
  mutating func note(_ value: UInt64, loud: Bool) {
    if value == 2 {
      flood.bServedAfter = flood.served
      return
    }
    flood.served += 1
    if flood.served == 1 { Flooder.send(flood.bClient, 2) }
    if flood.served < flood.total { Flooder.send(flood.aClient, 1) }
  }

  static func send(_ raw: UInt32, _ value: UInt64) {
    var c = TestIPC.EchoClient(channel: Handle(raw: raw))
    try? c.note(value, loud: false)
    _ = c.takeConnection().takeChannel().release()
  }

  mutating func say(_ text: String, times: UInt32) throws(EchoError) -> String { try echo.say(text, times: times) }
  mutating func swap(_ handle: consuming Handle) -> Handle { handle }
  mutating func noted() -> UInt64 { echo.noted() }
  mutating func reflect(_ s: TestIPC.Shaped) -> TestIPC.Shaped { s }
  mutating func carry(_ c: consuming TestIPC.Carried) -> TestIPC.Carried { echo.carry(c) }
  mutating func many(_ shapes: [TestIPC.Shaped], nested: [[UInt32]], maybe: [TestIPC.Point]?) -> [TestIPC.Shaped] {
    echo.many(shapes, nested: nested, maybe: maybe)
  }
  mutating func optionals(_ text: String?, bytes: [UInt8]?, point: TestIPC.Point?, handle: consuming Handle?) -> Handle? {
    echo.optionals(text, bytes: bytes, point: point, handle: handle)
  }
  mutating func draw(_ drawing: TestIPC.Drawing, last: TestIPC.Step?) -> [TestIPC.Step] {
    echo.draw(drawing, last: last)
  }
}

@Test func aBusyChannelDoesNotKeepTheDispatcherFromTheOthers() throws {
  let flood = Flood()
  let d = try IPCDispatcher()
  let a = try Channel.create(), b = try Channel.create()
  flood.aClient = a.a.raw
  flood.bClient = b.a.raw
  try d.add(TestIPC.EchoServer(channel: a.b, impl: Flooder(flood: flood)))
  try d.add(TestIPC.EchoServer(channel: b.b, impl: Flooder(flood: flood)))
  let thread = try Thread.spawn { try? d.run() }
  Flooder.send(flood.aClient, 1)  // the flood starts with one request
  #expect(eventually { flood.served == flood.total && flood.bServedAfter >= 0 })
  #expect(flood.bServedAfter >= 0 && flood.bServedAfter < flood.total,
          "B's request waited for A's \(flood.bServedAfter) requests, all of the flood")
  d.stop()
  try Thread.join(thread)
  d.removeAll()
  _ = a.a.release()
  _ = b.a.release()
}

/// A reply names the method it answers: one that names another is the peer
/// breaking the protocol, and its handles are closed.
@Test func aReplyToAnotherMethodIsRefused() async throws {
  let ends = try Channel.create()
  let raw = ends.b.release()
  let carried = try Channel.create()
  let carriedEnd = carried.b.release()
  let served = Task.detached { () -> Bool in
    let server = IPCServerConnection(channel: Handle(raw: raw))
    guard let (header, message) = try? server.nextRequest() else { return false }
    message.closeHandles()
    // A reply that names another method, with a handle that must not stay open.
    let wrong = try? IPCCodec.encode(
      MessageHeader(txid: header.txid, kind: .reply, ordinal: header.ordinal ^ 1), inlineSize: 16, Never.self
    ) { (e: inout Encoder) throws(WireError) in try e.storeString("x", at: 0) }
    guard let wrong else { return false }
    let withHandle = IPCMessage(bytes: wrong.bytes, handles: [carriedEnd])
    do throws(IPCError<Never>) { try server.send(withHandle) } catch { return false }
    return true
  }
  var client = TestIPC.EchoClient(channel: ends.a)
  var wireError: WireError?
  do throws(IPCError<EchoError>) { _ = try client.say("a", times: 1) } catch {
    if case .wire(let e) = error { wireError = e }
  }
  #expect(wireError == .unexpectedMessage)
  #expect(await served.value)
  let closed = isClosedAtOtherEnd(carried.a)
  #expect(closed, "the refused reply's handle is still open")
}

/// A call that timed out may have a reply still to come: the next call reads
/// it off the queue and drops it, rather than leaving it queued.
@Test func aLateReplyIsDroppedByTheNextCall() throws {
  let ends = try Channel.create()
  var client = IPCClientConnection(channel: Handle(raw: ends.a.release()))
  client.timeout = 1_000_000  // the server below never answers in time
  let request = try IPCCodec.encode(
    MessageHeader(txid: 0, kind: .request, ordinal: 0x1458_fe16_9955_bc11), inlineSize: 24, EchoError.self
  ) { (e: inout Encoder) throws(WireError) in
    try e.storeString("a", at: 0)
    try e.store(UInt32(1), at: 16)
  }
  func call() -> Status? {
    do throws(IPCError<EchoError>) { _ = try client.call(request, EchoError.self, trace: TestIPC._trace_Echo_say) } catch {
      if case .transport(let s) = error { return s }
    }
    return nil
  }
  #expect(call() == .timedOut)
  // The server reads the request late, and answers it now.
  let server = IPCServerConnection(channel: Handle(raw: ends.b.release()))
  let first = try server.nextRequest()
  let (header, message) = try #require(first)
  message.closeHandles()
  try server.send(try IPCCodec.encode(
    MessageHeader(txid: header.txid, kind: .reply, ordinal: header.ordinal), inlineSize: 16, Never.self
  ) { (e: inout Encoder) throws(WireError) in try e.storeString("late", at: 0) })
  #expect(call() == .timedOut)  // the second call's request is unanswered too
  var queued: Status?
  do throws(Status) { _ = try Channel.read(client.channel) } catch { queued = error }
  #expect(queued == .shouldWait, "the late reply is still queued at the client")
}

/// An error reply's code: 0 is no code, and a negative one this side doesn't
/// know is still the framework's (C takes it as it is).
@Test func errorCodesReadTheSameInSwiftAndC() throws {
  func reply(_ code: Int32) throws -> IPCMessage {
    try IPCCodec.encode(
      MessageHeader(txid: 1, kind: .reply, flags: HeaderFlags.error, ordinal: 1), inlineSize: 8, EchoError.self
    ) { (e: inout Encoder) throws(WireError) in try e.store(code, at: 0) }
  }
  var unknown: Status?
  if case .transport(let s) = errorReply(try reply(-9999), EchoError.self) { unknown = s }
  #expect(unknown == .internal)
  var zero: WireError?
  if case .wire(let e) = errorReply(try reply(0), EchoError.self) { zero = e }
  #expect(zero == .invalidValue)
}

/// What a server sends outside any entry's turn belongs to none: the outbox's
/// key goes back to 0 when an entry's turn ends.
@Test func theOutboxKeyIsNobodysBetweenTurns() throws {
  let d = try IPCDispatcher()
  let ends = try Channel.create()
  try d.add(TestIPC.EchoServer(channel: ends.b, impl: EchoImpl()))
  let thread = try Thread.spawn { try? d.run() }
  var client = TestIPC.EchoClient(channel: ends.a)
  #expect(try client.say("x", times: 1) == "x")
  d.stop()
  try Thread.join(thread)
  #expect(d.outbox.key == 0)
  d.removeAll()
}
