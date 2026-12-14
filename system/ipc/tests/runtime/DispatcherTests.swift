// SPDX-License-Identifier: BSD-3-Clause

// The dispatcher over SysHost (natively: bin/ipc-test): channels bound
// once, PERSISTENT, read and answered in arrays, from one thread.

@testable import Echo
@testable import IPC
import Synchronization
import Testing

/// Waits until `done`, or two seconds; whether it was done.
func eventually(_ done: () -> Bool) -> Bool {
  let deadline = Clock.monotonic() + 2_000_000_000
  while !done() {
    if Clock.monotonic() > deadline { return false }
    sleep(until: Clock.monotonic() + 1_000_000)
  }
  return true
}

final class Seen: Sendable {
  let value = Atomic<Int64>(0)
}

@Test func aDispatcherServesChannelsAndWatchesFromOneThread() throws {
  let d = try IPCDispatcher()
  var clients: [UInt32] = []
  var ids: [UInt64] = []
  for _ in 0..<3 {
    let ends = try Channel.create()
    ids.append(try d.add(TestIPC.EchoServer(channel: ends.b, impl: EchoImpl())) {
      (s: inout TestIPC.EchoServer<EchoImpl>) throws(IPCError<Never>) in try s.sendTicked(9, label: "woken")
    })
    clients.append(ends.a.release())
  }
  let counter = try Counter.create()
  let seen = Seen()
  let mine = try counter.duplicate().release()
  let watch = try d.watch(try counter.duplicate(), signals: Signals.positive) { _ in
    let held = Handle(raw: mine)
    if let n = try? Counter.read(held), n > 0 {
      try? Counter.add(held, -n)
      seen.value.add(n, ordering: .relaxed)
    }
    _ = held.release()
    return true
  }
  #expect(d.count == 4)
  let thread = try Thread.spawn { try? d.run() }

  var a = TestIPC.EchoClient(channel: Handle(raw: clients[0]))
  var b = TestIPC.EchoClient(channel: Handle(raw: clients[1]))
  var c = TestIPC.EchoClient(channel: Handle(raw: clients[2]))
  #expect(try a.say("x", times: 2) == "xx" && b.say("y", times: 1) == "y" && c.say("z", times: 3) == "zzz")

  d.wake(ids[1])
  guard case .ticked(let n, let label) = try b.nextEvent(deadline: Clock.monotonic() + 2_000_000_000) else {
    Issue.record("expected the woken event")
    return
  }
  #expect(n == 9 && label == "woken")

  // Forty one-way requests under one coalesced packet, drained.
  for n in UInt64(1)...40 { try c.note(n, loud: false) }
  #expect(try c.noted() == 820)

  try Counter.add(counter, 3)
  #expect(eventually { seen.value.load(ordering: .relaxed) == 3 })
  try Counter.add(counter, 4)
  #expect(eventually { seen.value.load(ordering: .relaxed) == 7 })

  _ = consume a
  #expect(eventually { d.count == 3 })
  d.unwatch(watch)
  #expect(eventually { d.count == 2 })
  try Counter.add(counter, 5)
  sleep(until: Clock.monotonic() + 20_000_000)
  #expect(seen.value.load(ordering: .relaxed) == 7)

  d.stop()
  try Thread.join(thread)
  d.removeAll()
  #expect(d.count == 0)
  var status: Status?
  do throws(IPCError<Never>) {
    _ = try b.noted()
  } catch {
    if case .transport(let s) = error { status = s }
  }
  #expect(status == .peerClosed)
  _ = consume c
  Sys.close(raw: mine)
}

/// A client that stops reading is hung up on once it is far behind, long
/// before the kernel's channel limit would end the server for writing to
/// it; one still within reach of its messages, and the others, are served.
@Test func aReaderFarBehindIsClosedAndOthersAreServed() throws {
  let d = try IPCDispatcher()
  let behind = try Channel.create(), other = try Channel.create()
  let wakes = Seen()
  let id = try d.add(TestIPC.EchoServer(channel: behind.b, impl: EchoImpl())) {
    (s: inout TestIPC.EchoServer<EchoImpl>) throws(IPCError<Never>) in
    for n in UInt32(0)..<100 { try s.sendTicked(n, label: "unread") }
    wakes.value.add(1, ordering: .relaxed)
  }
  _ = try d.add(TestIPC.EchoServer(channel: other.b, impl: EchoImpl()))
  let thread = try Thread.spawn { try? d.run() }
  var client = TestIPC.EchoClient(channel: other.a)

  // 900 unread: still open (the call after them is answered in turn).
  for i in Int64(1)...9 {
    d.wake(id)
    #expect(eventually { wakes.value.load(ordering: .relaxed) == i })
  }
  #expect(try client.say("x", times: 1) == "x")
  #expect(d.count == 2)
  // Up to 3000, still short of the kernel's 3500.
  for i in Int64(10)...30 where d.count == 2 {
    d.wake(id)
    #expect(eventually { wakes.value.load(ordering: .relaxed) == i || d.count == 1 })
  }
  #expect(eventually { d.count == 1 })
  #expect(try client.say("y", times: 1) == "y")
  // It was the backlog: the reader, still open, finds more than the limit
  // and less than the kernel's, then its peer gone.
  var unread = 0
  var end: Status? = nil
  while end == nil {
    do throws(Status) {
      _ = try Channel.read(behind.a)
      unread += 1
    } catch { end = error }
  }
  #expect(unread > 1024 && unread < 3500)
  #expect(end == .peerClosed)

  d.stop()
  _ = try Thread.join(thread)
}

/// A client can hand a server a channel end that can't be asked how much is
/// unread: it is closed too, not written to until the kernel's limit.
@Test func anEndThatCantBeAskedIsClosed() throws {
  let d = try IPCDispatcher()
  let ends = try Channel.create()
  let narrow = try ends.b.replace([.read, .write, .wait, .transfer])
  let wakes = Seen()
  let id = try d.add(TestIPC.EchoServer(channel: narrow, impl: EchoImpl())) {
    (s: inout TestIPC.EchoServer<EchoImpl>) throws(IPCError<Never>) in
    for n in UInt32(0)..<100 { try s.sendTicked(n, label: "unread") }
    wakes.value.add(1, ordering: .relaxed)
  }
  let thread = try Thread.spawn { try? d.run() }
  for i in Int64(1)...10 where d.count == 1 {
    d.wake(id)
    #expect(eventually { wakes.value.load(ordering: .relaxed) == i || d.count == 0 })
  }
  #expect(eventually { d.count == 0 })
  d.stop()
  _ = try Thread.join(thread)
  // The reader's end was held open throughout.
  _ = try? Channel.read(ends.a)
}
