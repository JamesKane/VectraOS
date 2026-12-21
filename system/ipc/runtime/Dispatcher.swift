// SPDX-License-Identifier: BSD-3-Clause

// One thread serving many things: endpoints (calls), signals, timers and wakes from other threads, over one Wait_Set. An endpoint's
// READABLE event is a hint: the dispatcher takes calls with polls (`ipc_recv`, deadline 1) until `wouldBlock`. Handlers run on the dispatcher's
// thread. `add`, `watch`, `unwatch`, `wake`, `after` and `stop` may be called from any thread. Don't block in `ipc_recv` on an endpoint a
// dispatcher watches: the receiver takes the call and the set hears nothing.

import Sys

public final class IPCDispatcher: @unchecked Sendable {
  final class Entry: @unchecked Sendable {
    let id: UInt64
    let object: UInt64                              // a handle number the caller keeps open for the watch's life
    let call: ((consuming Received, inout Message) -> Void)?
    let signal: ((UInt64) -> Bool)?                 // given the bits taken; false ends the watch
    var wake: (() -> Void)?
    var woken = false
    init(id: UInt64, object: UInt64, call: ((consuming Received, inout Message) -> Void)?, signal: ((UInt64) -> Bool)?, wake: (() -> Void)?) {
      self.id = id; self.object = object; self.call = call; self.signal = signal; self.wake = wake
    }
  }
  struct Timer { var id: UInt64; var at: UInt64; var run: () -> Void }
  struct State {
    var entries: [Entry] = []
    var timers: [Timer] = []
    var wakes: [UInt64] = []
    var removals: [UInt64] = []
    var last: UInt64 = 0
    var stopping = false
  }

  let set: Handle
  let doorbell: Handle
  let state = Locked(State())
  static var doorbellCookie: UInt64 { 0 }

  public init() throws(Status) {
    set = try WaitSet.create()
    doorbell = try Signal.create()
    try WaitSet.watch(set, doorbell, mask: 1, cookie: Self.doorbellCookie)
  }

  func ring() { try? Signal.raise(doorbell, 1) }

  func insert(object: UInt64, call: ((consuming Received, inout Message) -> Void)?, signal: ((UInt64) -> Bool)?, wake: (() -> Void)?) throws(Status) -> UInt64 {
    let entry = state.withLock { s -> Entry in
      s.last += 1
      let e = Entry(id: s.last, object: object, call: call, signal: signal, wake: wake)
      s.entries.append(e)
      return e
    }
    let h = Handle(raw: object)
    var failure: Status?
    do throws(Status) { try WaitSet.watch(set, h, mask: call != nil ? 1 : ~0, cookie: entry.id) } catch { failure = error }
    _ = h.release()
    if let failure { state.withLock { s in s.entries.removeAll { $0.id == entry.id } }; throw failure }
    return entry.id
  }

  /// Serves calls arriving on `endpoint` (a handle the caller keeps open; it needs REPLY): `handler` gets each and must reply to it.
  @discardableResult
  public func add(endpoint: borrowing Handle, wake: (() -> Void)? = nil, _ handler: @escaping (consuming Received, inout Message) -> Void) throws(Status) -> UInt64 {
    try insert(object: endpoint.raw, call: handler, signal: nil, wake: wake)
  }

  /// Calls `handler` with the bits taken each time one of the signal's bits is raised, until it returns false or `unwatch`.
  @discardableResult
  public func watch(signal: borrowing Handle, _ handler: @escaping (UInt64) -> Bool) throws(Status) -> UInt64 {
    try insert(object: signal.raw, call: nil, signal: handler, wake: nil)
  }

  /// Stops serving entry `id`, on the dispatcher's thread.
  public func unwatch(_ id: UInt64) { state.withLock { $0.removals.append(id) }; ring() }

  /// Asks the dispatcher to run entry `id`'s wake once (however often it is asked before it runs).
  public func wake(_ id: UInt64) {
    let ask = state.withLock { s -> Bool in
      guard let e = s.entries.first(where: { $0.id == id }), !e.woken else { return false }
      e.woken = true; s.wakes.append(id); return true
    }
    if ask { ring() }
  }

  /// Runs `body` on the dispatcher's thread at or after `at` (absolute ns).
  @discardableResult
  public func after(_ at: UInt64, _ body: @escaping () -> Void) -> UInt64 {
    let id = state.withLock { s -> UInt64 in s.last += 1; s.timers.append(Timer(id: s.last, at: at, run: body)); return s.last }
    ring()
    return id
  }

  public func stop() { state.withLock { $0.stopping = true }; ring() }

  func drain(_ e: Entry) {
    guard let call = e.call else { return }
    var m = Message()
    while true {
      let got: Received
      let h = Handle(raw: e.object)
      let r = Result.poll(h, &m)
      _ = h.release()
      guard let got = r else { return }
      call(got, &m)
      m = Message()
    }
  }

  func remove(_ id: UInt64) {
    let e = state.withLock { s -> Entry? in
      guard let i = s.entries.firstIndex(where: { $0.id == id }) else { return nil }
      return s.entries.remove(at: i)
    }
    if let e { let h = Handle(raw: e.object); try? WaitSet.watch(set, h, mask: 0, cookie: id); _ = h.release() }
  }

  /// Serves until `stop`.
  public func run() {
    var events = Events()
    while true {
      let next = state.withLock { s -> UInt64 in var t: UInt64 = 0; for x in s.timers where t == 0 || x.at < t { t = x.at }; return t }
      do { try WaitSet.wait(set, into: &events, deadline: next) } catch { if error != .timedOut { return }; events.count = 0 }
      for i in 0..<events.count {
        let cookie = events.cookie(i)
        if cookie == Self.doorbellCookie { _ = try? Signal.wait(doorbell, mask: 1, deadline: 1); continue }
        guard let e = state.withLock({ s in s.entries.first(where: { $0.id == cookie }) }) else { continue }
        if events.died(i) { remove(cookie); continue }
        if e.call != nil { drain(e) } else if let sig = e.signal {
          let h = Handle(raw: e.object)
          let bits = (try? Signal.wait(h, mask: ~0, deadline: 1)) ?? 0
          _ = h.release()
          if bits != 0 && !sig(bits) { remove(cookie) }
        }
      }
      let now = Clock.monotonic()
      let work = state.withLock { s -> (stop: Bool, removals: [UInt64], wakes: [UInt64], due: [Timer]) in
        var due: [Timer] = []
        var i = 0
        while i < s.timers.count { if UInt64(bitPattern: now) >= s.timers[i].at { due.append(s.timers.remove(at: i)) } else { i += 1 } }
        let r = (s.stopping, s.removals, s.wakes, due)
        s.removals = []; s.wakes = []
        for id in r.2 { s.entries.first(where: { $0.id == id })?.woken = false }
        return r
      }
      for id in work.removals { remove(id) }
      for id in work.wakes { if let e = state.withLock({ s in s.entries.first(where: { $0.id == id }) }) { e.wake?() } }
      for t in work.due { t.run() }
      if work.stop { return }
    }
  }
}

enum Result {
  /// One queued call or notice on `endpoint`, or nil when there is none (or it ended).
  static func poll(_ endpoint: borrowing Handle, _ m: inout Message) -> Received? {
    do throws(Status) { return try Endpoint.receive(endpoint, into: &m, deadline: 1) } catch { return nil }
  }
}
