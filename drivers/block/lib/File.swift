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

  /// Nil for a text with no geometry.
  public init?(_ text: String) {
    var geometry: (UInt64, Int)?
    var parts: [SdPartition] = []
    var writable = 0, refused = false
    for line in Array(text.utf8).split(separator: 0x0A) {
      let w = line.split(separator: 0x20)
      guard let key = w.first else { continue }
      if key.elementsEqual("geometry".utf8) {
        guard geometry == nil, w.count == 3, let n = Self.number(w[1]), let s = Self.number(w[2]), s >= 512, s <= 65536 else { return nil }
        geometry = (n, Int(s))
      } else if key.elementsEqual("part".utf8), w.count == 4, let a = Self.number(w[2]), let b = Self.number(w[3]), a <= b {
        parts.append(SdPartition(name: String(decoding: w[1], as: UTF8.self), start: a, end: b))
      } else if key.elementsEqual("readonly".utf8) {
        if w.count == 2, w[1].elementsEqual("0".utf8) { writable += 1 } else { refused = true }
      }
    }
    guard let geometry else { return nil }
    (sectors, sectorSize) = geometry
    partitions = parts
    readOnly = refused || writable != 1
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

  /// The disk at `unit`'s (`/dev/sdF0`); nil if its `ctl` can't be read.
  public static func read(_ unit: String, in ns: Namespace) -> SdControl? {
    guard let text = ns.readText(unit + "/ctl") else { return nil }
    return SdControl(text)
  }
}

public final class SdFile: @unchecked Sendable {
  public let path: String
  public let control: SdControl
  /// Its place on the disk.
  public let partition: SdPartition
  public var readOnly: Bool { control.readOnly }
  public var sectorSize: Int { control.sectorSize }
  /// In bytes.
  public let size: UInt64
  /// How often its driver has gone and it was opened again.
  public private(set) var reopened = 0

  /// How long a request waits for a driver to come back.
  let patience: Int64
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
  /// The driver didn't come back in time: the next request looks once.
  var gone = false

  struct Opened: ~Copyable {
    var data: NodeIPC.NodeClient
    var ctl: NodeIPC.NodeClient
    let control: SdControl
    let partition: SdPartition
  }

  /// The file at `path`: a unit's `data` or one of its partitions.
  public init(_ path: String, in ns: Namespace, patience: Int64 = 30_000_000_000) throws(NamespaceError) {
    let bytes = Array(path.utf8)
    guard let slash = bytes.lastIndex(of: 0x2F), slash > 0 else { throw .badPath }
    let unit = String(decoding: bytes[..<slash], as: UTF8.self)
    let name = String(decoding: bytes[(slash + 1)...], as: UTF8.self)
    let o = try Self.open(name, of: unit, in: ns)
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
        guard try data.write(offset: offset + UInt64(done), Array(bytes[done..<(done + n)])) == UInt32(n) else { break }
        done += n
      }
      return done
    }
    guard wrote == bytes.count else { throw .io }
  }

  /// What was written before is durable once this returns.
  public func flush() throws(NodeIPC.NodeError) {
    _ = try request { () throws(NodeIPC.NodeClient.Failure) in try ctl.write(offset: 0, Array("flush".utf8)) }
  }

  /// Whether a request of `count` bytes goes on a ring: from the first one
  /// longer than a message holds.
  func attached(for count: Int) -> Bool {
    if ring != nil { return true }
    guard count > NodeIPC.maxIO, !refused else { return false }
    ring = try? NodeBulkChannel(attachingTo: &data, slots: Self.ringSlots, dataSize: Self.ringData)
    // The driver's own deadline ends a request, and its end the wait.
    ring?.timeout = .max
    refused = ring == nil
    return ring != nil
  }

  func request<R>(_ body: () throws(NodeIPC.NodeClient.Failure) -> R) throws(NodeIPC.NodeError) -> R {
    lock.lock()
    defer { lock.unlock() }
    var times = 0
    while true {
      do throws(NodeIPC.NodeClient.Failure) { return try body() } catch {
        switch error {
        case .remote(let e): throw e
        case .wire: throw .io
        case .transport:
          times += 1
          guard times <= Self.most, reopen() else { throw .io }
        }
      }
    }
  }

  /// The file open again on the driver that is there now, once one is.
  func reopen() -> Bool {
    ring = nil
    refused = false
    let name = partition.name
    let end = gone ? 0 : Clock.monotonic() + patience
    while true {
      if let o = try? Self.open(name, of: unit, in: ns) {
        gone = true
        // Another disk, or the table has changed: not this file.
        guard o.partition == partition, o.control.sectors == control.sectors, o.control.sectorSize == control.sectorSize,
          o.control.readOnly == control.readOnly
        else { return false }
        data = o.data
        ctl = o.ctl
        reopened += 1
        gone = false
        return true
      }
      guard Clock.monotonic() < end else { break }
      sleep(until: Clock.monotonic() + 50_000_000)
    }
    gone = true
    return false
  }
}
