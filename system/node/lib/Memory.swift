// SPDX-License-Identifier: BSD-3-Clause

// The memory and doorbells Node uses of the kernel, over Athanor's objects
// and, for the host's tests and tools, over system/sys/host's.

import IPC

/// Memory a file's bytes are in, or a ring's.
public enum NodeMemory {
  public static let page = 4096
  public static func rounded(_ size: Int) -> Int { (size + page - 1) & ~(page - 1) }

#if hasFeature(Embedded) || VECTRAOS
  public static func create(size: Int) throws(Status) -> Handle { try Sys.Memory.create(pages: UInt64(rounded(size) / page)) }

  /// Its first `length` bytes mapped.
  public static func map(_ memory: borrowing Handle, length: Int, writable: Bool = true) throws(Status) -> Mapping {
    try Mapping(memory, length: UInt64(length), writable: writable)
  }

  /// The same of a memory another program gave (`Mapping(shared:)`).
  public static func map(shared memory: borrowing Handle, length: Int) throws(Status) -> Mapping {
    try Mapping(shared: memory, length: UInt64(length))
  }

  /// Its length, or nil if it may change under who maps it (resizable, paged).
  public static func fixedSize(_ memory: borrowing Handle) -> Int? {
    guard let info = try? Sys.Memory.info(memory), !info.resizable, !info.paged else { return nil }
    return Int(info.pages) * page
  }

  /// A handle a client may read and map it by, and run it if `executable`; `noRights` if this one can't be run.
  public static func share(_ memory: borrowing Handle, executable: Bool) throws(Status) -> Handle {
    try memory.duplicate(Rights.mapRead | Rights.inspect | Rights.grant | (executable ? Rights.mapExec : Rights(0)))
  }
#else
  public static func create(size: Int) throws(Status) -> Handle { try VMO.create(size: size) }

  public static func map(_ memory: borrowing Handle, length: Int, writable: Bool = true) throws(Status) -> Mapping {
    try VMO.map(memory, length: rounded(length), writable: writable)
  }

  public static func map(shared memory: borrowing Handle, length: Int) throws(Status) -> Mapping { try map(memory, length: length) }

  /// Its length. (A resizable, discardable or pager-backed VMO is refused by the map.)
  public static func fixedSize(_ memory: borrowing Handle) -> Int? { try? VMO.size(memory) }

  public static func share(_ memory: borrowing Handle, executable: Bool) throws(Status) -> Handle {
    let have = try memory.info().rights
    guard !executable || have.contains(.execute) else { throw .accessDenied }
    return try memory.duplicate(have.intersection(Rights(rawValue: Rights.basic.rawValue | Rights.read.rawValue
      | Rights.map.rawValue | Rights.getProperty.rawValue | (executable ? Rights.execute.rawValue : 0))))
  }
#endif
}

/// What one side of a ring pair sleeps on and the other rings.
public struct NodeBell: ~Copyable {
  let handle: Handle

  init(_ handle: consuming Handle) { self.handle = handle }

#if hasFeature(Embedded) || VECTRAOS
  /// What a watch of it, or a wait, hears.
  static var rung: UInt64 { 1 }
  static var gone: UInt64 { 2 }

  public static func create() throws(Status) -> NodeBell { NodeBell(try Signal.create()) }

  /// The end to give a peer who sleeps on it (and may ring it too).
  func shared() throws(Status) -> Handle { try handle.duplicate(Rights.raise | Rights.wait | Rights.grant) }

  /// The end to give a peer who only rings it: it hears when the last copy closes.
  func ringer() throws(Status) -> Handle { try Doorbell.create(signal: handle, ring: Self.rung, gone: Self.gone) }

  /// Rings a bell this side sleeps on, or one it was given to share.
  public func ring() { try? Signal.raise(handle, Self.rung) }

  /// Rings a `ringer`.
  func ringPeer() { try? Doorbell.ring(handle) }

  /// Whether it rang since it was last asked. A side about to sleep asks
  /// this after saying so (`prepareSleep`): seen rung, it works on instead.
  public func take() -> Bool { (try? Signal.wait(handle, mask: Self.rung, deadline: 1)) != nil }

  /// Waits for a ring until `deadline` (monotonic ns).
  public func wait(deadline: Int64 = .max) throws(Status) {
    let bits = try Signal.wait(handle, mask: Self.rung | Self.gone, deadline: deadline == .max ? 0 : UInt64(Swift.max(deadline, 2)))
    if bits & Self.gone != 0 { throw .revoked }
  }

  /// `body` on the dispatcher's thread at each ring, until it returns false: the watch's id.
  @discardableResult
  public func watch(_ dispatcher: IPCDispatcher, _ body: @escaping () -> Bool) throws(Status) -> UInt64 {
    try dispatcher.watch(try handle.duplicate(Rights.wait), signals: Self.rung) { _ in body() }
  }
#else
  public static func create() throws(Status) -> NodeBell { NodeBell(try Counter.create()) }

  func shared() throws(Status) -> Handle { try handle.duplicate() }
  func ringer() throws(Status) -> Handle { try handle.duplicate() }
  public func ring() { try? Counter.add(handle, 1) }
  func ringPeer() { ring() }

  /// Its dispatcher or wait hears a counter rise to positive, and a ring that
  /// came between a read and the subtraction of what it read leaves the
  /// counter positive, so no ring after rises it again: hence asked again
  /// before every sleep.
  public func take() -> Bool {
    guard let rung = try? Counter.read(handle), rung > 0 else { return false }
    try? Counter.add(handle, -rung)
    return true
  }

  /// Waits for a ring until `deadline` (monotonic ns).
  public func wait(deadline: Int64 = .max) throws(Status) {
    try Counter.wait(handle, until: 1, deadline: deadline)
    _ = take()
  }

  @discardableResult
  public func watch(_ dispatcher: IPCDispatcher, _ body: @escaping () -> Bool) throws(Status) -> UInt64 {
    try dispatcher.watch(try handle.duplicate(), signals: Signals.positive) { _ in body() }
  }
#endif
}

/// Waits for a ring pair's completions: the client's bell, or its server's end.
struct NodeBellWait: ~Copyable {
#if hasFeature(Embedded) || VECTRAOS
  init(_ bell: borrowing NodeBell, server: borrowing NodeIPC.NodeClient) throws(Status) {}

  func wait(_ bell: borrowing NodeBell, deadline: Int64) throws(Status) { try bell.wait(deadline: deadline) }
#else
  let port: Handle

  init(_ bell: borrowing NodeBell, server: borrowing NodeIPC.NodeClient) throws(Status) {
    let port = try Port.create()
    try Port.bind(port, Binding.signals(bell.handle.raw, Signals.positive, key: 1, persistent: true))
    try Port.bind(port, Binding.signals(server.connection.channel.raw, Signals.peerClosed, key: 2))
    self.port = port
  }

  func wait(_ bell: borrowing NodeBell, deadline: Int64) throws(Status) {
    if try Port.wait(port, deadline: deadline).key == 2 { throw .peerClosed }
    _ = bell.take()
  }
#endif
}

extension Status {
#if hasFeature(Embedded) || VECTRAOS
  /// The service is gone, or this session with it: another connection may be had.
  var isLost: Bool { self == .revoked || self == .stale }
  /// The call was refused before any server saw it.
  var neverRan: Bool { self == .stale }
  static var badLayout: Status { .invalid }
#else
  var isLost: Bool { self == .peerClosed }
  var neverRan: Bool { false }
  static var badLayout: Status { .invalidArgs }
#endif
}
