// SPDX-License-Identifier: BSD-3-Clause

// A disk's client: what a unit's `ctl` says (`SdControl`), and a disk's or a
// partition's file (`SdFile`) as a program that keeps its data there uses
// it. Its reads and writes are messages until one is longer than a message
// holds, then a ring (D103), each waited for. When the driver ends, the
// file is opened again on the one that takes its place, and what was asked
// is asked again: a read reads the same bytes, a write writes them to the
// same place, and what was answered before is in the device, which a
// driver's end doesn't lose. The disk must be the one it was: the same
// size and, for a partition, the same place.
//
// A request ends within the file's patience whatever became of the driver,
// unless one has taken it: a call no driver takes times out, and an open,
// which asks the service whether or not a driver is there to serve it, is
// made on a thread of its own and waited for no longer.

import IPC
import Node
import Sys

/// A unit's `ctl`, read.
public struct SdControl: Equatable, Sendable {
  public var sectors: UInt64
  public var sectorSize: Int
  /// `data` first.
  public var partitions: [SdPartition]
  /// Unless the disk says `readonly 0`, it is not to be written.
  public var readOnly: Bool
  /// The partitions of a read-only disk that may be written all the same.
  public var writable: [String]

  /// Whether the unit's file `name` isn't to be written.
  public func isReadOnly(_ name: String) -> Bool {
    if !readOnly { return false }
    for w in writable where NodeIPC.same(w, name) { return false }
    return true
  }

  /// Nil for a text with no geometry.
  public init?(_ text: String) {
    var geometry: (UInt64, Int)?
    var parts: [SdPartition] = []
    var writable = 0, refused = false, named: [String] = []
    for line in Array(text.utf8).split(separator: 0x0A) {
      let w = line.split(separator: 0x20)
      guard let key = w.first else { continue }
      if key.elementsEqual("geometry".utf8) {
        guard geometry == nil, w.count == 3, let n = Self.number(w[1]), let s = Self.number(w[2]), s >= 512, s <= 65536 else { return nil }
        geometry = (n, Int(s))
      } else if key.elementsEqual("part".utf8), w.count == 4, let a = Self.number(w[2]), let b = Self.number(w[3]), a <= b {
        parts.append(SdPartition(name: String(decoding: w[1], as: UTF8.self), start: a, end: b))
      } else if key.elementsEqual("writable".utf8), w.count == 2 {
        named.append(String(decoding: w[1], as: UTF8.self))
      } else if key.elementsEqual("readonly".utf8) {
        if w.count == 2, w[1].elementsEqual("0".utf8) { writable += 1 } else { refused = true }
      }
    }
    guard let geometry else { return nil }
    (sectors, sectorSize) = geometry
    partitions = parts
    readOnly = refused || writable != 1
    self.writable = named
  }

  static func number(_ digits: ArraySlice<UInt8>) -> UInt64? {
    guard !digits.isEmpty, digits.count <= 19 else { return nil }
    var n: UInt64 = 0
    for d in digits {
      guard d >= 0x30, d <= 0x39 else { return nil }
      n = n * 10 + UInt64(d - 0x30)
    }
    return n
  }

  /// The disk at `unit`'s (`/dev/sdF0`); nil if its `ctl` can't be read, or
  /// isn't within `patience`.
  public static func read(_ unit: String, in ns: Namespace, patience: Int64 = SdFile.patience) -> SdControl? {
    guard let asked = try? SdOpening<String>({ () throws(NamespaceError) in
      guard let text = ns.readText(unit + "/ctl") else { throw .notFound }
      return text
    }), asked.wait(until: Clock.monotonic() + patience), let text = try? asked.take() else { return nil }
    return SdControl(text)
  }
}

/// Something opened on a thread of its own, so that who wants it can stop
/// waiting: the open itself has no end if nothing serves what it asks. One
/// left so keeps its thread until the service answers or goes.
final class SdOpening<R: ~Copyable>: @unchecked Sendable {
  private let lock = Lock()
  private var over = false
  private var made: R?
  private var failure: NamespaceError?

  init(_ body: @escaping @Sendable () throws(NamespaceError) -> R) throws(NamespaceError) {
    do throws(Status) {
      _ = try Thread.spawn { [self] in
        do throws(NamespaceError) { finish(try body(), nil) } catch { finish(nil, error) }
      }
    } catch { throw .transport(error) }
  }

  private func finish(_ r: consuming R?, _ e: NamespaceError?) {
    lock.lock()
    defer { lock.unlock() }
    made = consume r
    failure = e
    over = true
  }

  /// Whether it has ended.
  var ended: Bool {
    lock.lock()
    defer { lock.unlock() }
    return over
  }

  /// Waits for its end, until `deadline`; whether it has ended.
  func wait(until deadline: Int64) -> Bool {
    var pause: Int64 = 250_000
    while !ended {
      let now = Clock.monotonic()
      guard now < deadline else { return false }
      sleep(until: min(deadline, now + pause))
      pause = min(pause * 2, 20_000_000)
    }
    return true
  }

  /// What it made, once it has ended: given once.
  func take() throws(NamespaceError) -> R {
    lock.lock()
    defer { lock.unlock() }
    var out: R?
    swap(&out, &made)
    guard let out else { throw failure ?? .transport(.timedOut) }
    return out
  }
}

public final class SdFile: @unchecked Sendable {
  public let path: String
  public let control: SdControl
  /// Its place on the disk.
  public let partition: SdPartition
  public var readOnly: Bool { control.isReadOnly(partition.name) }
  public var sectorSize: Int { control.sectorSize }
  /// In bytes.
  public let size: UInt64
  /// How often its driver has gone and it was opened again.
  public private(set) var reopened = 0
  /// How the last request a driver didn't answer failed.
  public private(set) var lost: Status?

  /// How long a request waits for a driver, unless `init` is told.
  public static let patience: Int64 = 30_000_000_000
  let patience: Int64
  /// When the request being made gives up on a driver that hasn't taken it.
  var end: Int64 = 0
  /// A request that ends its driver each time isn't asked for ever.
  static let most = 5
  static let ringSlots = 16, ringData = 1 << 20

  let ns: Namespace
  let unit: String
  let lock = Lock()
  var data: NodeIPC.NodeClient
  var ctl: NodeIPC.NodeClient
  var ring: NodeBulkChannel?
  /// The disk gives no ring.
  var refused = false
  /// A request gave up: until one is answered, each waits a second at most.
  var gone = false
  /// The open under way since the driver went.
  var opening: SdOpening<Opened>?

  struct Opened: ~Copyable {
    var data: NodeIPC.NodeClient
    var ctl: NodeIPC.NodeClient
    let control: SdControl
    let partition: SdPartition
  }

  /// The file at `path`: a unit's `data` or one of its partitions. It fails
  /// as `transport(timedOut)` if no driver has answered within `patience`.
  public init(_ path: String, in ns: Namespace, patience: Int64 = SdFile.patience) throws(NamespaceError) {
    let bytes = Array(path.utf8)
    guard let slash = bytes.lastIndex(of: 0x2F), slash > 0 else { throw .badPath }
    let unit = String(decoding: bytes[..<slash], as: UTF8.self)
    let name = String(decoding: bytes[(slash + 1)...], as: UTF8.self)
    let first = try Self.begin(name, of: unit, in: ns)
    guard first.wait(until: Clock.monotonic() + patience) else { throw .transport(.timedOut) }
    let o = try first.take()
    self.path = path
    self.ns = ns
    self.unit = unit
    self.patience = patience
    control = o.control
    partition = o.partition
    size = (o.partition.end - o.partition.start) * UInt64(o.control.sectorSize)
    data = o.data
    ctl = o.ctl
  }

  static func begin(_ name: String, of unit: String, in ns: Namespace) throws(NamespaceError) -> SdOpening<Opened> {
    try SdOpening { () throws(NamespaceError) in try open(name, of: unit, in: ns) }
  }

  static func open(_ name: String, of unit: String, in ns: Namespace) throws(NamespaceError) -> Opened {
    var ctl = try ns.open(unit + "/ctl")
    let text: String
    do throws(NodeIPC.NodeClient.Failure) { text = try ctl.readText() } catch { throw NamespaceError(error) }
    guard let control = SdControl(text) else { throw .wire(.invalidValue) }
    for p in control.partitions where NodeIPC.same(p.name, name) {
      return Opened(data: try ns.open(unit + "/" + name), ctl: ctl, control: control, partition: p)
    }
    throw .notFound
  }

  // MARK: Requests

  /// The bytes from `offset`, `count` of them or up to the file's end.
  public func read(at offset: UInt64, count: Int) throws(NodeIPC.NodeError) -> [UInt8] {
    guard offset < size, count > 0 else { return [] }
    let n = Int(min(UInt64(count), size - offset))
    let bytes = try request { () throws(NodeIPC.NodeClient.Failure) -> [UInt8] in
      if attached(for: n) { return try ring!.read(at: offset, count: n) }
      var out: [UInt8] = []
      out.reserveCapacity(n)
      while out.count < n {
        limit()
        let part = try data.read(offset: offset + UInt64(out.count), max: UInt32(min(n - out.count, NodeIPC.maxIO)))
        if part.isEmpty { break }
        out += part
      }
      return out
    }
    guard bytes.count == n else { throw .io }
    return bytes
  }

  /// Writes `bytes`, whole sectors within the file, at `offset`. On a
  /// read-only disk it is `denied` and nothing is sent.
  public func write(at offset: UInt64, _ bytes: [UInt8]) throws(NodeIPC.NodeError) {
    guard !readOnly else { throw .denied }
    let sector = UInt64(sectorSize)
    guard offset % sector == 0, UInt64(bytes.count) % sector == 0, offset <= size, UInt64(bytes.count) <= size - offset else { throw .invalid }
    guard !bytes.isEmpty else { return }
    let wrote = try request { () throws(NodeIPC.NodeClient.Failure) -> Int in
      if attached(for: bytes.count) { return try ring!.write(at: offset, bytes) }
      var done = 0
      while done < bytes.count {
        let n = min(bytes.count - done, NodeIPC.maxIO)
        limit()
        guard try data.write(offset: offset + UInt64(done), Array(bytes[done..<(done + n)])) == UInt32(n) else { break }
        done += n
      }
      return done
    }
    guard wrote == bytes.count else { throw .io }
  }

  /// What was written before is durable once this returns.
  public func flush() throws(NodeIPC.NodeError) {
    _ = try request { () throws(NodeIPC.NodeClient.Failure) in
      limit()
      return try ctl.write(offset: 0, Array("flush".utf8))
    }
  }

  /// Whether a request of `count` bytes goes on a ring: from the first one
  /// longer than a message holds.
  func attached(for count: Int) -> Bool {
    if ring != nil { return true }
    guard count > NodeIPC.maxIO, !refused else { return false }
    limit()
    ring = try? NodeBulkChannel(attachingTo: &data, slots: Self.ringSlots, dataSize: Self.ringData)
    // The driver's own deadline ends a request, and its end the wait.
    ring?.timeout = .max
    refused = ring == nil
    return ring != nil
  }

  /// The next message waits for a driver to take it until `end`.
  func limit() {
    let left = max(end - Clock.monotonic(), 1)
    data.connection.timeout = left
    ctl.connection.timeout = left
  }

  func request<R>(_ body: () throws(NodeIPC.NodeClient.Failure) -> R) throws(NodeIPC.NodeError) -> R {
    lock.lock()
    defer { lock.unlock() }
    end = Clock.monotonic() + (gone ? min(patience, 1_000_000_000) : patience)
    var times = 0
    while true {
      do throws(NodeIPC.NodeClient.Failure) {
        let r = try body()
        gone = false
        return r
      } catch {
        switch error {
        case .remote(let e): throw e
        case .wire: throw .io
        case .transport(let s):
          lost = s
          times += 1
          // Not taken in time: the driver is there, and serves nothing.
          if s == .timedOut { gone = true }
          guard s != .timedOut, times <= Self.most, reopen() else { throw .io }
        }
      }
    }
  }

  /// The file open again on the driver that is there now, once one is; false
  /// at `end`. An open still under way then is left for the next request to
  /// look at, and no second is started beside it.
  func reopen() -> Bool {
    ring = nil
    refused = false
    while true {
      if opening == nil { opening = try? Self.begin(partition.name, of: unit, in: ns) }
      if let o = opening {
        guard o.wait(until: end) else { break }
        opening = nil
        if let o = try? o.take() {
          // Another disk, or the table has changed: not this file.
          guard o.partition == partition, o.control.sectors == control.sectors, o.control.sectorSize == control.sectorSize,
            o.control.isReadOnly(partition.name) == readOnly
          else { break }
          data = o.data
          ctl = o.ctl
          reopened += 1
          return true
        }
      }
      guard Clock.monotonic() < end else { break }
      sleep(until: Clock.monotonic() + 50_000_000)
    }
    gone = true
    return false
  }
}
