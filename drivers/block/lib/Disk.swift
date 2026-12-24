// SPDX-License-Identifier: BSD-3-Clause

// A disk as a block driver gives it (D106): requests that end when the disk
// says, their deadline (Deadline.swift), a thread's way to wait for one,
// and the partitions its table names. sd(3)'s directory (Sd.swift)
// is served over it.

import Node
import Synchronization
import Sys

public enum SdOp: Sendable { case read, write }

/// A request's bytes: a part of a ring's data area or of a buffer, valid
/// until the request's `done`, and the disk's alone until then.
@safe public struct SectorBuffer: @unchecked Sendable {
  public let bytes: UnsafeMutableRawBufferPointer
  @unsafe public init(_ bytes: UnsafeMutableRawBufferPointer) { unsafe self.bytes = bytes }
  public var count: Int { unsafe bytes.count }
}

/// A disk, as a driver gives it: its sectors, and requests that end when
/// `done` is called, from any thread.
public protocol Disk: AnyObject, Sendable {
  /// What ctl's `inquiry` says.
  var name: String { get }
  var sectors: UInt64 { get }
  var sectorSize: Int { get }
  var readOnly: Bool { get }
  /// Of a disk that is read-only, the sectors that may be written all the
  /// same, `last` included.
  var writablePart: (first: UInt64, last: UInt64)? { get }
  /// Reads or writes `data.count / sectorSize` sectors from `sector`.
  func start(_ op: SdOp, sector: UInt64, _ data: SectorBuffer, done: @escaping @Sendable (NodeIPC.NodeError?) -> Void)
  /// Calls `done` once everything written and answered before it is
  /// durable (at once, with no cache to flush).
  func flush(done: @escaping @Sendable (NodeIPC.NodeError?) -> Void)
  /// A request is past its deadline: the device is stopped and reset, and
  /// everything outstanding fails, its buffers touched no more. A disk that
  /// can't stop its device safely only says so.
  func reset()
}

extension Disk {
  public var writablePart: (first: UInt64, last: UInt64)? { nil }
  /// The sectors served: no more than a 64-bit count of bytes holds, so
  /// that `sectors * sectorSize` never overflows, whatever a device says.
  public var capacity: UInt64 { min(sectors, UInt64(Int64.max) / UInt64(max(sectorSize, 1))) }
}

/// A partition: its name and sectors, `end` excluded.
public struct SdPartition: Equatable, Sendable {
  public var name: String
  public var start: UInt64
  public var end: UInt64
  public init(name: String, start: UInt64, end: UInt64) {
    self.name = name
    self.start = start
    self.end = end
  }

  /// Whether it may be written on `disk`: all of it, or not at all.
  func isWritable(on disk: Disk) -> Bool {
    if !disk.readOnly { return true }
    guard let part = disk.writablePart, end > start else { return false }
    return start >= part.first && end - 1 <= part.last
  }
}

/// A word one thread sleeps on and another moves.
final class FutexWord: @unchecked Sendable {
  let word = Atomic<UInt32>(0)

  var value: UInt32 { word.load(ordering: .acquiring) }

  /// Moves the word and wakes its sleeper.
  func move() {
    word.wrappingAdd(1, ordering: .releasing)
    unsafe Futex.wake(address, count: 1)
  }

  /// Sleeps while the word is `seen`, until `deadline` at most, if any.
  func sleep(_ seen: UInt32, deadline: Int64? = nil) {
    if let deadline {
      try? unsafe Futex.wait(address, current: seen, deadline: deadline)
    } else {
      try? unsafe Futex.wait(address, current: seen)
    }
  }

  var address: UnsafeMutablePointer<UInt32> {
    unsafe withUnsafePointer(to: word) { unsafe UnsafeMutablePointer(mutating: UnsafeRawPointer($0).assumingMemoryBound(to: UInt32.self)) }
  }
}

/// Waits for one request: the dispatcher's way to do a message's read,
/// write or flush.
final class Waiter: @unchecked Sendable {
  let done = FutexWord()
  var failure: NodeIPC.NodeError?

  func finish(_ e: NodeIPC.NodeError?) {
    failure = e
    done.move()
  }

  func wait() -> NodeIPC.NodeError? {
    while done.value == 0 { done.sleep(0) }
    return failure
  }
}

// MARK: GPT

extension GPT {
  /// A disk's partitions, from its table (`Table`): each named by its
  /// entry's name, its spaces and control bytes `_`, so that a name is one
  /// word of `ctl`'s line. A name sd can't hold, or none, is `partN` (its
  /// entry's number); `data`, `ctl` and a name already taken get the
  /// entry's number after them, until no other has it. No table is no
  /// partitions; nil is a table that couldn't be read. A table whose
  /// primary copy fails its checks is the backup's, which is said.
  public static func partitions(_ disk: Disk) -> [SdPartition]? {
    let sectors = disk.capacity
    guard sectors > 2 else { return [] }
    var failed = false
    let found = Table.read(sectorSize: disk.sectorSize, sectors: sectors) { sector, count in
      let bytes = read(disk, sector: sector, count: count)
      if bytes == nil { failed = true }
      return bytes
    }
    guard let table = found else { return failed ? nil : [] }
    if table.fromBackup {
      Log.warning("sd: \(disk.name): the primary partition table is damaged: the backup's is served")
    }
    var out: [SdPartition] = []
    for e in table.used {
      guard e.first <= e.last, e.last < sectors else { continue }
      var name = servedName(e.name)
      if !NodeIPC.isValidName(name) || NodeIPC.same(name, "..") { name = "part\(e.index + 1)" }
      while NodeIPC.same(name, "data") || NodeIPC.same(name, "ctl") || out.contains(where: { NodeIPC.same($0.name, name) }) {
        name += "\(e.index + 1)"
      }
      out.append(SdPartition(name: name, start: e.first, end: e.last + 1))
    }
    return out
  }

  /// `name` with each space and control byte made `_`.
  static func servedName(_ name: String) -> String {
    var bytes: [UInt8] = []
    for b in name.utf8 { bytes.append(b <= 0x20 || b == 0x7F ? 0x5F : b) }
    return String(decoding: bytes, as: UTF8.self)
  }

  public static func read(_ disk: Disk, sector: UInt64, count: Int) -> [UInt8]? {
    var bytes = [UInt8](repeating: 0, count: count * disk.sectorSize)
    let failure = unsafe bytes.withUnsafeMutableBytes { b in DiskRequest.transfer(disk, .read, sector: sector, unsafe SectorBuffer(b)) }
    return failure == nil ? bytes : nil
  }
}

// MARK: A thread's own requests

/// Functions of a disk, not methods of `Disk`: called from another module
/// on an `any Disk`, a protocol extension's method that Embedded Swift 6.4
/// can't specialize is compiled, with no diagnostic, to a trap.
public enum DiskRequest {
  /// Reads or writes whole sectors from `sector` and waits for it: what
  /// failed, or nil.
  public static func transfer(_ disk: Disk, _ op: SdOp, sector: UInt64, _ data: SectorBuffer) -> NodeIPC.NodeError? {
    let w = Waiter()
    disk.start(op, sector: sector, data) { w.finish($0) }
    return w.wait()
  }

  /// Flushes and waits for it.
  public static func flush(_ disk: Disk) -> NodeIPC.NodeError? {
    let w = Waiter()
    disk.flush { w.finish($0) }
    return w.wait()
  }
}
