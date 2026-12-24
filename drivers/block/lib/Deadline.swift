// SPDX-License-Identifier: BSD-3-Clause

// The one deadline over a Disk (D106): a request a disk doesn't answer in
// time has the disk reset. A request's time is 30 s, and a second for each
// MiB outstanding when it starts, itself included, so a long request and
// those queued behind it aren't taken for a hung one. One thread a unit
// sleeps to the earliest deadline: a disk whose requests end in time wakes
// it at most once in 30 s, and an idle one not at all. The clock is given,
// so a test moves time and calls `check` itself.

import Node
import Sys

public final class SdDeadline: @unchecked Sendable {
  /// What a request is given, and how many bytes a second past it.
  public static let limit: Int64 = 30_000_000_000
  public static let bytesPerSecond: Int64 = 1 << 20

  struct Outstanding {
    var id: UInt64
    var due: Int64
    var bytes: Int
    var disk: Disk
    /// Its disk has been told: it is told once.
    var told: Bool
  }

  let now: @Sendable () -> Int64
  let watches: Bool
  let lock = Lock()
  var out: [Outstanding] = []
  var bytes = 0
  var last: UInt64 = 0
  /// Until when the watcher sleeps.
  var sleeping = Int64.max
  var watching = false
  /// What the watcher sleeps on.
  let word = FutexWord()

  /// `watches`: whether a thread of its own calls `check` (a test calls it
  /// itself).
  public init(now: @escaping @Sendable () -> Int64 = { Clock.monotonic() }, watches: Bool = true) {
    self.now = now
    self.watches = watches
  }

  /// `disk`, its requests held to the deadline.
  public func watched(_ disk: Disk) -> Disk { Watched(disk, self) }

  /// A request of `size` bytes on `disk` starts: its number.
  func began(_ disk: Disk, _ size: Int) -> UInt64 {
    let at = now()
    let (id, wake, start) = lock.withLock { () -> (UInt64, Bool, Bool) in
      last += 1
      bytes += size
      let due = at + Self.limit + Int64(bytes) / Self.bytesPerSecond * 1_000_000_000
      out.append(Outstanding(id: last, due: due, bytes: size, disk: disk, told: false))
      let start = watches && !watching
      if start { watching = true }
      return (last, due < sleeping, start)
    }
    if start {
      do throws(Status) { _ = try Thread.spawn { [self] in watch() } } catch { lock.withLock { watching = false } }
    } else if wake {
      word.move()
    }
    return id
  }

  func ended(_ id: UInt64) {
    lock.withLock {
      guard let i = out.firstIndex(where: { $0.id == id }) else { return }
      bytes -= out[i].bytes
      out.remove(at: i)
    }
  }

  /// Resets each disk that has a request past its deadline, once for it.
  public func check() {
    let at = now()
    var disks: [Disk] = []
    lock.withLock {
      for i in out.indices where !out[i].told && out[i].due <= at {
        out[i].told = true
        let disk = out[i].disk
        if !disks.contains(where: { $0 === disk }) { disks.append(disk) }
      }
    }
    for disk in disks {
      Log.warning("sd: \(disk.name): a request unanswered past its deadline")
      disk.reset()
    }
  }

  func watch() {
    while true {
      let seen = word.value
      let due = lock.withLock { () -> Int64 in
        var due = Int64.max
        for r in out where !r.told && r.due < due { due = r.due }
        sleeping = due
        return due
      }
      if due <= now() {
        check()
        continue
      }
      word.sleep(seen, deadline: due == .max ? nil : due)
    }
  }
}

/// A disk whose requests are held to the deadline.
final class Watched: Disk, @unchecked Sendable {
  let base: Disk
  let deadline: SdDeadline

  init(_ base: Disk, _ deadline: SdDeadline) {
    self.base = base
    self.deadline = deadline
  }

  var name: String { base.name }
  var sectors: UInt64 { base.sectors }
  var sectorSize: Int { base.sectorSize }
  var readOnly: Bool { base.readOnly }
  var writablePart: (first: UInt64, last: UInt64)? { base.writablePart }

  func start(_ op: SdOp, sector: UInt64, _ data: SectorBuffer, done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    let id = deadline.began(base, data.count)
    base.start(op, sector: sector, data) { [deadline] e in
      deadline.ended(id)
      done(e)
    }
  }

  func flush(done: @escaping @Sendable (NodeIPC.NodeError?) -> Void) {
    let id = deadline.began(base, 0)
    base.flush { [deadline] e in
      deadline.ended(id)
      done(e)
    }
  }

  func reset() { base.reset() }
}
