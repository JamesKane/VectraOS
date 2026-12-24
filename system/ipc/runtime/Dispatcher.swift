// SPDX-License-Identifier: BSD-3-Clause

// One thread serving many things: servers, endpoints (calls), signals, timers and wakes from other threads, over one Wait_Set. An
// endpoint's READABLE event is a hint: the dispatcher takes calls with polls (`ipc_recv`, deadline 1) until `wouldBlock`. Handlers run on
// the dispatcher's thread. Its calls may come from any thread. Don't block in `ipc_recv` on an endpoint a dispatcher watches: the receiver
// takes the call and the set hears nothing.
//
// A Wait_Set watches 63 things, so a program that serves many connections doesn't give each an endpoint: `connect` makes them badges on
// one endpoint of the dispatcher's own.

import Sys

public final class IPCDispatcher: @unchecked Sendable {
  final class Entry: @unchecked Sendable {
    let id: UInt64
    let object: UInt64                              // a handle number the caller keeps open for the watch's life
    let call: ((consuming Received, inout Message) -> Void)?
    let signal: ((UInt64) -> Bool)?                 // given the bits taken; false ends the watch
    let mask: UInt64                                // the signal's bits it takes
    let wake: (() -> Void)?
    /// A server (no object of its own: its connections' endpoint has the entry that watches), or the connections of an endpoint.
    var served: IPCServed?
    var connections: IPCConnections?
    var owned: Owned?
    var woken = false
    init(id: UInt64, object: UInt64 = 0, call: ((consuming Received, inout Message) -> Void)? = nil, signal: ((UInt64) -> Bool)? = nil,
         mask: UInt64 = ~0, wake: (() -> Void)? = nil) {
      self.id = id; self.object = object; self.call = call; self.signal = signal; self.mask = mask; self.wake = wake
    }
  }
  /// A handle an entry keeps open.
  final class Owned {
    let handle: Handle
    init(_ handle: consuming Handle) { self.handle = handle }
  }
  struct Timer { var id: UInt64; var at: UInt64; var run: () -> Void }
  struct State {
    /// By id, which only grows: a new one goes at the end.
    var entries: [Entry] = []

    func index(_ id: UInt64) -> Int? {
      var low = 0, high = entries.count
      while low < high {
        let mid = (low + high) / 2
        if entries[mid].id < id { low = mid + 1 } else { high = mid }
      }
      return low < entries.count && entries[low].id == id ? low : nil
    }
    func entry(_ id: UInt64) -> Entry? { index(id).map { entries[$0] } }
    var timers: [Timer] = []
    var wakes: [UInt64] = []
    var removals: [UInt64] = []
    var last: UInt64 = 0
    var stopping = false
  }

  let set: Handle
  let doorbell: Handle
  let state = Locked(State())
  /// The connections made on an endpoint of its own (`connect`).
  var shared: IPCConnections?
  let sharedLock = Lock()
  /// The serving ends `pair` gave, not served yet.
  let pairs = Locked<[(end: RawHandle, grant: IPCGrant)]>([])
  static var doorbellCookie: UInt64 { 0 }

  public init() throws(Status) {
    set = try WaitSet.create()
    doorbell = try Signal.create()
    try WaitSet.watch(set, doorbell, mask: 1, cookie: Self.doorbellCookie)
  }

  func ring() { try? Signal.raise(doorbell, 1) }

  /// Adds an entry, and watches its object.
  func insert(_ make: (UInt64) -> Entry) throws(Status) -> UInt64 {
    let entry = state.withLock { s -> Entry in
      s.last += 1
      let e = make(s.last)
      s.entries.append(e)
      return e
    }
    guard entry.object != 0 else { return entry.id }
    let h = Handle(raw: entry.object)
    var failure: Status?
    do throws(Status) { try WaitSet.watch(set, h, mask: entry.call != nil ? 1 : entry.mask, cookie: entry.id) } catch { failure = error }
    _ = h.release()
    if let failure { state.withLock { s in if let i = s.index(entry.id) { s.entries.remove(at: i) } }; throw failure }
    return entry.id
  }

  // MARK: servers

  /// Serves `server`, made with a channel (`init(channel:impl:)`), until its client is gone: the capability's copies and the sessions made
  /// through them have closed. It serves one session at a time. `wake` runs on the dispatcher's thread for each `wake(id)`, with the server.
  /// Returns the server's id.
  @discardableResult
  public func add<S: IPCServing & ~Copyable>(
    _ server: consuming S, wake: @escaping (inout S) throws(IPCError<Never>) -> Void = { _ in }
  ) throws(Status) -> UInt64 {
    var server = server
    guard let endpoint = server.connection.endpoint.take() else { throw .invalid }
    let served = serving(server, wake: wake)
    if let grant = reserved(endpoint) {
      settle(grant, endpoint) { grant.ready = served }
      return served.id
    }
    do throws(Status) { _ = try listen(endpoint, IPCGrant(ready: served, more: nil)) } catch { drop(served); throw error }
    return served.id
  }

  /// `server`, made without a channel, as a connection's (`connect`, `listen`).
  public func serving<S: IPCServing & ~Copyable>(
    _ server: consuming S, wake: @escaping (inout S) throws(IPCError<Never>) -> Void = { _ in }
  ) -> IPCServed {
    let served = IPCServed(server, wake: wake)
    served.id = state.withLock { s -> UInt64 in
      s.last += 1
      let e = Entry(id: s.last)
      e.served = served
      s.entries.append(e)
      return s.last
    }
    return served
  }

  /// A connection on the dispatcher's own endpoint: the capability to give a client. Its first session has `served`; each one after it a
  /// server `more` makes, or with none, `served` once it is free.
  public func connect(_ served: IPCServed, more: (() -> IPCServed?)? = nil) throws(Status) -> Handle {
    do throws(Status) { return try connect(IPCGrant(ready: served, more: more)) } catch { drop(served); throw error }
  }

  func connect(_ grant: IPCGrant) throws(Status) -> Handle {
    sharedLock.lock(); defer { sharedLock.unlock() }
    if let shared { return try shared.connect(grant) }
    let endpoint = try Endpoint.create()
    let made = connections(endpoint, own: nil) {}
    _ = try watch(made)
    shared = made
    return try made.connect(grant)
  }

  /// A connection's two ends, as `Channel.create`'s, on the dispatcher's own endpoint: `b` may only be served by this dispatcher (`add`,
  /// `listen`). Who attaches to `a` before that waits for it. Dropped, `b` refuses who attaches from then on; `refuse` tells those who wait
  /// too.
  public func pair() throws(Status) -> Channel.Ends {
    let grant = IPCGrant(ready: nil, more: nil)
    let a = try connect(grant)
    let b = try a.duplicate(Rights.call)
    grant.unserved = b.raw
    pairs.withLock { all in
      all.removeAll { !Handle.isOpen(raw: $0.end) }
      all.append((b.raw, grant))
    }
    return Channel.Ends(a: a, b: b)
  }

  /// Closes a `pair`'s serving end: nothing will serve it.
  public func refuse(_ end: consuming Handle) {
    if let grant = reserved(end) { settle(grant, end) {} }
  }

  /// A pair's connection is served or refused on the dispatcher's thread, where its attaches come. The end stays open until then: closed, it
  /// would refuse them.
  func settle(_ grant: IPCGrant, _ end: consuming Handle, _ make: @escaping () -> Void) {
    let kept = Owned(end)
    after(1) { [self] in
      make()
      shared?.settled(grant)
      _ = kept
    }
  }

  /// The connection a `pair`'s serving end stands for.
  func reserved(_ end: borrowing Handle) -> IPCGrant? {
    let raw = end.raw
    return pairs.withLock { all in
      guard let i = all.firstIndex(where: { $0.end == raw }) else { return nil }
      return all.remove(at: i).grant
    }
  }

  /// Serves every session attached to `endpoint` with a server `more` makes for it (nil refuses it). Returns the endpoint's id.
  @discardableResult
  public func listen(_ endpoint: consuming Handle, _ more: @escaping () -> IPCServed?) throws(Status) -> UInt64 {
    if let grant = reserved(endpoint) {
      settle(grant, endpoint) { grant.more = more }
      return 0
    }
    return try listen(endpoint, IPCGrant(ready: nil, more: more))
  }

  func listen(_ endpoint: consuming Handle, _ grant: IPCGrant) throws(Status) -> UInt64 {
    let id = Locked<UInt64>(0)
    let made = connections(endpoint, own: grant) { [self] in unwatch(id.withLock { $0 }) }
    let given = try watch(made)
    id.withLock { $0 = given }
    return given
  }

  func connections(_ endpoint: consuming Handle, own: IPCGrant?, finished: @escaping () -> Void) -> IPCConnections {
    IPCConnections(endpoint: endpoint, own: own, ended: { [self] served in forget(served.id) }, finished: finished)
  }

  func watch(_ connections: IPCConnections) throws(Status) -> UInt64 {
    try insert { id in
      let e = Entry(id: id, object: connections.endpoint.raw, call: { got, m in connections.take(got, &m) })
      e.connections = connections
      return e
    }
  }

  /// A server that never served.
  func drop(_ served: IPCServed) { served.close(); forget(served.id) }
  func forget(_ id: UInt64) { state.withLock { s in if let i = s.index(id) { s.entries.remove(at: i) } } }

  // MARK: endpoints and signals

  /// Serves calls arriving on `endpoint` (a handle the caller keeps open; it needs REPLY): `handler` gets each and must reply to it.
  @discardableResult
  public func add(endpoint: borrowing Handle, wake: (() -> Void)? = nil, _ handler: @escaping (consuming Received, inout Message) -> Void) throws(Status) -> UInt64 {
    let raw = endpoint.raw
    return try insert { Entry(id: $0, object: raw, call: handler, wake: wake) }
  }

  /// Calls `handler` with the bits taken each time one of the signal's bits is raised, until it returns false or `unwatch`.
  @discardableResult
  public func watch(signal: borrowing Handle, _ handler: @escaping (UInt64) -> Bool) throws(Status) -> UInt64 {
    try watch(observing: signal.raw, signals: ~0, handler)
  }

  /// As `watch(signal:)` for the bits `signals`, of a Signal the dispatcher owns meanwhile.
  @discardableResult
  public func watch(_ signal: consuming Handle, signals: UInt64, _ handler: @escaping (UInt64) -> Bool) throws(Status) -> UInt64 {
    let owned = Owned(signal)
    return try insert { id in
      let e = Entry(id: id, object: owned.handle.raw, signal: handler, mask: signals)
      e.owned = owned
      return e
    }
  }

  /// As `watch(signal:)` for the bits `signals`, of a Signal (its handle's number) the caller keeps open and `unwatch`es before it closes it.
  @discardableResult
  public func watch(observing signal: RawHandle, signals: UInt64, _ handler: @escaping (UInt64) -> Bool) throws(Status) -> UInt64 {
    try insert { Entry(id: $0, object: signal, signal: handler, mask: signals) }
  }

  /// How many servers, endpoints and signals it has.
  public var count: Int { state.withLock { $0.entries.count } }

  /// Drops every server, endpoint and watch: for a service that is done, once `run` has returned.
  public func removeAll() {
    let all = state.withLock { s -> [UInt64] in s.entries.map { $0.id } }
    for id in all { remove(id) }
    sharedLock.lock(); shared = nil; sharedLock.unlock()
  }

  /// Stops serving entry `id` (a server's client is told), on the dispatcher's thread.
  public func unwatch(_ id: UInt64) { state.withLock { $0.removals.append(id) }; ring() }

  /// Asks the dispatcher to run entry `id`'s wake once (however often it is asked before it runs).
  public func wake(_ id: UInt64) {
    let ask = state.withLock { s -> Bool in
      guard let e = s.entry(id), !e.woken else { return false }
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
      guard let i = s.index(id) else { return nil }
      return s.entries.remove(at: i)
    }
    guard let e else { return }
    if e.object != 0 { let h = Handle(raw: e.object); try? WaitSet.watch(set, h, mask: 0, cookie: id); _ = h.release() }
    e.served?.close()
  }

  /// Serves until `stop`.
  public func run() {
    var events = Events()
    while true {
      let next = state.withLock { s -> UInt64 in var t: UInt64 = 0; for x in s.timers where t == 0 || x.at < t { t = x.at }; return t }
      // (A timer already due, at 1, makes the wait a poll, which says `wouldBlock`.)
      do { try WaitSet.wait(set, into: &events, deadline: next) } catch {
        guard error == .timedOut || error == .wouldBlock else { return }
        events.count = 0
      }
      for i in 0..<events.count {
        let cookie = events.cookie(i)
        if cookie == Self.doorbellCookie { _ = try? Signal.wait(doorbell, mask: 1, deadline: 1); continue }
        guard let e = state.withLock({ s in s.entry(cookie) }) else { continue }
        if events.died(i) { remove(cookie); continue }
        if e.call != nil { drain(e) } else if let sig = e.signal {
          let h = Handle(raw: e.object)
          let bits = (try? Signal.wait(h, mask: e.mask, deadline: 1)) ?? 0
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
        for id in r.2 { s.entry(id)?.woken = false }
        return r
      }
      for id in work.removals { remove(id) }
      for id in work.wakes {
        guard let e = state.withLock({ s in s.entry(id) }) else { continue }
        e.wake?()
        guard let served = e.served, let wake = served.wake else { continue }
        do throws(IPCError<Never>) { try wake() } catch { drop(served) }
      }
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
