// SPDX-License-Identifier: BSD-3-Clause

/// A generated server: what a dispatcher drives.
public protocol IPCServing: ~Copyable {
  var connection: IPCServerConnection { get set }
  /// Serves one message already read from its channel.
  mutating func handle(_ message: IPCMessage) throws(IPCError<Never>)
}

/// The replies and events the servers send while the dispatcher serves
/// them, written together in one array (channel_write, D41). Only the
/// dispatcher's thread touches it.
final class IPCOutbox {
  /// The entry being served, whose messages these are.
  var key: UInt64 = 0
  var keys: [UInt64] = []
  var items: [Channel.Outgoing] = []

  func append(_ message: IPCMessage, to channel: UInt32) {
    keys.append(key)
    items.append(Channel.Outgoing(channel: channel, bytes: message.bytes, handles: message.handles))
  }

  /// Drops entry `key`'s messages and those for `channel` sent for no
  /// entry (from a watch's handler), closing their handles: before its
  /// channel closes, whose number may be reused.
  func discard(_ key: UInt64, channel: UInt32?) {
    var i = 0
    while i < keys.count {
      if keys[i] == key || (keys[i] == 0 && items[i].channel == channel) {
        for h in items[i].handles { Sys.close(raw: h) }
        keys.remove(at: i)
        items.remove(at: i)
      } else {
        i += 1
      }
    }
  }

  /// Writes them all; the keys of the entries whose writes failed.
  func flush() -> [UInt64] {
    guard !items.isEmpty else { return [] }
    var failed: [UInt64] = []
    if (try? Channel.write(&items)) == nil {
      failed = keys  // nothing went (the call refused the array)
    } else {
      for i in items.indices where items[i].status != .ok { failed.append(keys[i]) }
    }
    keys.removeAll(keepingCapacity: true)
    items.removeAll(keepingCapacity: true)
    return failed
  }
}

/// Serves many channels from one thread. Each channel is bound to the
/// dispatcher's port once, PERSISTENT (object_bind): a packet comes when it
/// becomes readable or its peer closes, so the dispatcher reads it until it
/// would block. A wakeup takes up to CROI_PORT_MAX_PACKETS packets, reads
/// one message from every ready channel in one channel_read array, has
/// their servers handle them, and writes every reply and event in one
/// channel_write array, round after round until no channel has more. Another
/// thread may ask it to do something for a server (`wake`, such as sending
/// queued events), so each server is only ever touched by the dispatcher's
/// thread. A channel whose reader has stopped taking what it is sent is
/// closed (`backlogLimit`). It can watch other objects too (`watch`: a
/// ring's counter), on the same thread.
///
/// `add`, `watch`, `unwatch`, `wake` and `stop` may be called from any thread.
public final class IPCDispatcher: @unchecked Sendable {
  final class Entry: @unchecked Sendable {
    /// The channel or watched object, which the entry's closures own.
    let object: UInt32
    let signals: UInt32
    /// A server's: serves one message read from its channel.
    let handle: ((IPCMessage) throws(IPCError<Never>) -> Void)?
    /// A watch's: given the signals observed; false when it is done.
    let observe: ((UInt32) -> Bool)?
    let wake: () throws(IPCError<Never>) -> Void
    /// A wake packet is queued for it and not yet taken (under the
    /// entries' lock): another `wake` meanwhile queues nothing.
    var woken = false
    /// A server's: what has been written to its channel since the kernel
    /// was last asked how much of it is unread (the dispatcher's thread).
    var written = 0

    init(server object: UInt32, handle: @escaping (IPCMessage) throws(IPCError<Never>) -> Void,
         wake: @escaping () throws(IPCError<Never>) -> Void) {
      self.object = object
      signals = Signals.readable | Signals.peerClosed
      self.handle = handle
      observe = nil
      self.wake = wake
    }

    init(watch object: UInt32, signals: UInt32, observe: @escaping (UInt32) -> Bool) {
      self.object = object
      self.signals = signals
      handle = nil
      self.observe = observe
      wake = {}
    }
  }

  /// A watched object, owned by its entry.
  final class Owned {
    let handle: Handle
    init(_ handle: consuming Handle) { self.handle = handle }
  }

  /// A server, kept where the entry's closures can reach it.
  final class Box<S: IPCServing & ~Copyable> {
    var server: S
    init(_ server: consuming S) { self.server = server }
  }

  /// Entries by id, in an array sorted by id: ids only grow, so a new one
  /// goes at the end. (No hashed collections in tier 0: Embedded Swift's
  /// need libm and a random seed.)
  struct Entries {
    var ids: [UInt64] = []
    var all: [Entry] = []
    var lastID: UInt64 = 0

    var count: Int { ids.count }

    func index(_ id: UInt64) -> Int? {
      var low = 0, high = ids.count
      while low < high {
        let mid = (low + high) / 2
        if ids[mid] < id { low = mid + 1 } else { high = mid }
      }
      return low < ids.count && ids[low] == id ? low : nil
    }

    subscript(id: UInt64) -> Entry? { index(id).map { all[$0] } }

    mutating func append(_ id: UInt64, _ entry: Entry) {
      ids.append(id)
      all.append(entry)
    }

    mutating func remove(_ id: UInt64) -> Entry? {
      guard let i = index(id) else { return nil }
      ids.remove(at: i)
      return all.remove(at: i)
    }
  }

  /// What `stop` and `unwatch` ask when the port had no room for their packet:
  /// `run` looks at it each time it wakes (the port holds packets then).
  struct Requests {
    var stop = false
    var removals: [UInt64] = []
  }

  /// How many messages a wakeup serves from one channel before it goes back
  /// to the port: a channel that never runs dry doesn't keep the others,
  /// `stop` or `unwatch` waiting.
  static var roundsPerWakeup: Int { 8 }

  /// A channel whose reader has this many messages unread is closed: it has
  /// stopped reading, and the kernel ends a process that writes to a channel
  /// past `kernelLimit` unread.
  static var backlogLimit: Int { 1024 }
  static var kernelLimit: Int { 3500 }
  /// The kernel is asked once in this many writes to a channel.
  static var writesPerCount: Int { 512 }

  let port: Handle
  let entries = Locked(Entries())
  let requests = Locked(Requests())
  let outbox = IPCOutbox()
  /// Channels that had more to serve when a wakeup ended (the dispatcher's
  /// thread only): served first by the next, which doesn't wait for them.
  var carried: [UInt64] = []

  public init() throws(Status) { port = try Port.create() }

  /// How many channels it serves and objects it watches.
  public var count: Int { entries.withLock { $0.count } }

  /// Serves `server`'s channel until its client closes it. `wake` runs on
  /// the dispatcher's thread for each `wake(id)`, with the server. Returns
  /// the server's id.
  @discardableResult
  public func add<S: IPCServing & ~Copyable>(
    _ server: consuming S, wake: @escaping (inout S) throws(IPCError<Never>) -> Void = { _ in }
  ) throws(Status) -> UInt64 {
    server.connection.outbox = outbox
    let box = Box(server)
    let entry = Entry(
      server: box.server.connection.channel.raw,
      handle: { (message: IPCMessage) throws(IPCError<Never>) in try box.server.handle(message) },
      wake: { () throws(IPCError<Never>) in try wake(&box.server) })
    return try insert(entry)
  }

  /// Calls `handler` on the dispatcher's thread with the signals observed
  /// each time one of `signals` rises on `object` (a PERSISTENT binding:
  /// one that stays asserted calls it no more, so the handler clears what
  /// it was told of, as a reader drains a channel), until it returns false
  /// or `unwatch`. The dispatcher owns `object` meanwhile. Returns the
  /// watch's id.
  @discardableResult
  public func watch(_ object: consuming Handle, signals: UInt32, _ handler: @escaping (UInt32) -> Bool) throws(Status)
    -> UInt64
  {
    let owned = Owned(object)
    let entry = Entry(watch: owned.handle.raw, signals: signals) { (observed: UInt32) -> Bool in
      withExtendedLifetime(owned) { handler(observed) }
    }
    return try insert(entry)
  }

  /// As `watch`, of an object someone else owns (`object`, a handle's number):
  /// the dispatcher binds it and closes nothing. The caller keeps it open for as
  /// long as the watch lasts, and `unwatch`es it before it closes it, if the
  /// watch has not ended: a closed handle's number may be another object's.
  @discardableResult
  public func watch(observing object: UInt32, signals: UInt32, _ handler: @escaping (UInt32) -> Bool) throws(Status)
    -> UInt64
  {
    try insert(Entry(watch: object, signals: signals, observe: handler))
  }

  /// Stops a watch (dropping its object) or a server (closing its
  /// channel): the dispatcher does it on its thread, as it does a wake,
  /// so no server is closed while it serves one.
  public func unwatch(_ id: UInt64) {
    do throws(Status) {
      try Port.queue(port, Packet(key: id, payload: (Self.removal, 0, 0, 0)))
    } catch {
      requests.withLock { $0.removals.append(id) }  // the port is full: it wakes anyway
    }
  }

  /// A user packet's payload.0 that asks for its key's removal.
  static var removal: UInt64 { 1 }

  /// Adds an entry and binds its object, once and for good.
  func insert(_ entry: Entry) throws(Status) -> UInt64 {
    let id = entries.withLock { e in
      e.lastID += 1
      e.append(e.lastID, entry)
      return e.lastID
    }
    // The entry owns the object: borrow its number, then give it back.
    let object = Handle(raw: entry.object)
    var failure: Status?
    do throws(Status) {
      try object.bind(port: port, key: id, signals: entry.signals, persistent: true)
    } catch {
      failure = error
    }
    _ = object.release()
    if let failure {
      _ = entries.withLock { $0.remove(id) }
      throw failure
    }
    return id
  }

  /// A connection's two ends, one of them for this dispatcher to serve.
  public func pair() throws(Status) -> Ends { try Channel.create() }

  /// Asks the dispatcher to run server `id`'s wake, once however often
  /// it is asked before the dispatcher takes it: a wake says "look
  /// again", and a stream readied for every waiting session each time a
  /// service settles (net's, per frame) otherwise queued packets faster
  /// than one thread takes them, past the port's limit, which kills.
  public func wake(_ id: UInt64) {
    let queue = entries.withLock { e -> Bool in
      guard let entry = e[id], !entry.woken else { return false }
      entry.woken = true
      return true
    }
    guard queue else { return }
    do throws(Status) {
      try Port.queue(port, Packet(key: id))
    } catch {
      entries.withLock { e in e[id]?.woken = false }
    }
  }

  /// Makes `run` return, once it has served what it was woken for.
  public func stop() {
    do throws(Status) {
      try Port.queue(port, Packet(key: 0))
    } catch {
      requests.withLock { $0.stop = true }  // the port is full: it wakes anyway
    }
  }

  /// Drops every server, closing their channels: for a service that is
  /// done, once `run` has returned.
  public func removeAll() {
    // Moved out, then dropped outside the lock: a server's deinit may
    // unwatch. (A copy isn't enough: the optimizer may release the
    // original's storage last, under the lock.)
    var all = Entries()
    entries.withLock { e in
      all.lastID = e.lastID
      swap(&all, &e)
    }
    withExtendedLifetime(all.all) {}
  }

  /// Serves until `stop`.
  public func run() throws(Status) {
    while true {
      var packets: [Packet] = []
      do throws(Status) {
        // Channels left over from the last wakeup are served without waiting.
        packets = try Port.wait(port, deadline: carried.isEmpty ? infiniteDeadline : 0,
                                max: Int(CROI_PORT_MAX_PACKETS))
      } catch {
        if error != .timedOut || carried.isEmpty { throw error }
      }
      var stopping = false
      var ready = carried
      carried = []
      for packet in packets {
        if packet.type == CROI_PKT_TYPE_USER {
          if packet.key == 0 {
            stopping = true
          } else if packet.payload.0 == Self.removal {
            remove(packet.key)
          } else if let entry = entries.withLock({ e -> Entry? in
            // Taken: a wake asked for from here on is queued again.
            e[packet.key]?.woken = false
            return e[packet.key]
          }) {
            outbox.key = packet.key
            do throws(IPCError<Never>) { try entry.wake() } catch { remove(packet.key) }
            outbox.key = 0
          }
          continue
        }
        guard let entry = entries.withLock({ $0[packet.key] }) else { continue }  // removed meanwhile
        if let observe = entry.observe {
          if !observe(packet.observed) { remove(packet.key) }
        } else if !ready.contains(packet.key) {
          ready.append(packet.key)
        }
      }
      let asked = requests.withLock { r -> Requests in
        defer { r = Requests() }
        return r
      }
      for id in asked.removals { remove(id) }
      try serve(ready)
      if stopping || asked.stop { return }
    }
  }

  /// Reads the ready channels in arrays until each would block, its
  /// server handling each message, and writes their replies and events
  /// after each round. A channel whose client has gone, or whose server
  /// fails, is dropped with its server.
  func serve(_ ready: [UInt64]) throws(Status) {
    var ready = ready
    var rounds = 0
    while true {
      dropBehind()
      for key in outbox.flush() { remove(key) }
      guard !ready.isEmpty else { return }
      if rounds == Self.roundsPerWakeup {
        carried = ready
        return
      }
      rounds += 1
      let round = entries.withLock { e in ready.compactMap { key in e[key].map { (key, $0) } } }
      var reads = round.map { Channel.Incoming(channel: $0.1.object) }
      try Channel.read(&reads)
      ready.removeAll(keepingCapacity: true)
      for (i, (key, entry)) in round.enumerated() {
        switch reads[i].status {
        case .ok:
          guard let m = reads[i].message, let handle = entry.handle else { continue }
          outbox.key = key
          do throws(IPCError<Never>) {
            try handle(IPCMessage(bytes: m.bytes, handles: m.handles))
            ready.append(key)  // it may have more
          } catch {
            remove(key)
          }
          outbox.key = 0
        case .shouldWait:
          break  // drained: the next message brings a packet
        default:
          remove(key)  // peerClosed: the client has gone
        }
      }
    }
  }

  /// Closes the channels whose readers are too far behind, before what is
  /// held for them is written.
  func dropBehind() {
    var behind: [UInt64] = []
    var i = 0
    while i < outbox.keys.count {
      // A run of one entry's messages.
      let key = outbox.keys[i], channel = outbox.items[i].channel
      var n = 1
      while i + n < outbox.keys.count && outbox.keys[i + n] == key && outbox.items[i + n].channel == channel { n += 1 }
      i += n
      let found = entries.withLock { e -> (UInt64, Entry)? in
        if let entry = e[key] { return (key, entry) }
        for (id, entry) in zip(e.ids, e.all) where entry.handle != nil && entry.object == channel { return (id, entry) }
        return nil
      }
      guard let (id, entry) = found, !behind.contains(id) else { continue }
      entry.written += n
      guard entry.written >= Self.writesPerCount else { continue }
      let end = Handle(raw: channel)  // borrowed: its server owns it
      // An end that can't be asked (no INSPECT: its client made it so) is
      // closed too, or it would be written to until the kernel ends us.
      let unread = try? Channel.pending(end)
      _ = end.release()
      if let unread, unread <= Self.backlogLimit, unread + n <= Self.kernelLimit {
        entry.written = n  // not yet in the kernel's count
      } else {
        behind.append(id)
      }
    }
    for id in behind { remove(id) }
  }

  /// Drops an entry and its unsent messages: a server closes its channel,
  /// a watch its object, either ending its binding (outside the lock: a
  /// server's deinit may unwatch).
  func remove(_ key: UInt64) {
    let removed = entries.withLock { $0.remove(key) }
    outbox.discard(key, channel: removed?.handle != nil ? removed?.object : nil)
    _ = removed
  }
}
