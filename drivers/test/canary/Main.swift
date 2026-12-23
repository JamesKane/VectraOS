// SPDX-License-Identifier: BSD-3-Clause

// bin/canary: a test's driver that takes the memory other drivers are given and
// give back, and fills it with words of its own: a device that still writes the
// memory of a driver that has ended spoils them, and one that still reads it puts
// them where they show, on a disk say. The memory comes from the kernel's contiguous
// pool, which only a device's driver may use, so this is one, of QEMU's edu
// device, whose Stream it needs and which it leaves alone. One command at a
// time, written to `ctl`:
//
//   take          every free run of the pool, but for 8 MiB it frees at `leave`
//   grab          from now, whatever comes free, on a thread of its own
//   leave         no more, and the 8 MiB are free again
//   drop          all it holds
//
// `status` counts what it holds and what `grab` took since `take`; `spoiled`
// reads all of it, for the words that aren't its own any more.

import DriverHost
import IPC
import Node
import Sys

/// Every 8 bytes of what it holds: "CANARY!\n", which check-block.sh looks for
/// on the disks.
let mark: UInt64 = 0x0A21_5952_414E_4143

final class Keeper: @unchecked Sendable {
  let stream: Handle
  let lock = Lock()
  var held: [Run] = [], reserve: [Run] = []
  var grabbed = 0, grabbing = false

  final class Run {
    let mapping: Mapping
    let bytes: Int
    init?(_ stream: borrowing Handle, pages: UInt64) {
      guard let m = try? Memory.contiguous(pages: pages, stream: stream), let map = try? Mapping(m, length: pages * 4096) else { return nil }
      mapping = map
      bytes = Int(pages) * 4096
      let words = unsafe mapping.address.assumingMemoryBound(to: UInt64.self)
      for i in 0..<bytes / 8 { unsafe words[i] = mark }
    }
    var spoiled: Int {
      let words = unsafe mapping.address.assumingMemoryBound(to: UInt64.self)
      var n = 0
      for i in 0..<bytes / 8 where unsafe words[i] != mark { n += 1 }
      return n
    }
  }

  init(_ stream: consuming Handle) { self.stream = stream }

  /// Every free run, the largest first. Under the lock. The bytes taken.
  func sweep(from largest: UInt64) -> Int {
    var pages = largest, took = 0
    while pages > 0 {
      if let r = Run(stream, pages: pages) { held.append(r); took += r.bytes } else { pages /= 2 }
    }
    return took
  }

  func take() {
    lock.withLock {
      if reserve.isEmpty, let r = Run(stream, pages: 2048) { reserve.append(r) }
      _ = sweep(from: 4096)
      grabbed = 0
    }
  }

  func grab() throws(NodeError) {
    guard lock.withLock({ () -> Bool in if grabbing { return false }; grabbing = true; return true }) else { throw .invalid }
    do throws(Status) { _ = try Thread.spawn { self.watch() } } catch { throw .io }
  }

  func watch() {
    while lock.withLock({ () -> Bool in
      guard grabbing else { return false }
      grabbed += sweep(from: 32)
      return true
    }) { sleep(until: Clock.monotonic() + 50_000) }
  }

  func leave() { lock.withLock { grabbing = false; reserve = [] } }
  func drop() { lock.withLock { grabbing = false; reserve = []; held = [] } }

  var status: String {
    lock.withLock {
      var bytes = 0
      for r in held { bytes += r.bytes }
      return "held \(bytes)\ngrabbed \(grabbed)\n"
    }
  }

  /// Off the lock, which `grab` needs often.
  var spoiled: Int {
    let runs = lock.withLock { held }
    var n = 0
    for r in runs { n += r.spoiled }
    return n
  }
}

@main struct Canary {
  static func main() {
    let start = Startup.current
    var device = DeviceResources(take: { start.take($0)?.release() })
    guard let stream = device.takeBTI() else { Process.exit(code: 3) }
    let keeper = Keeper(stream)
    do throws(Status) {
      let dispatcher = try IPCDispatcher()
      let tree = NodeTree(dispatcher: dispatcher)
      tree.text("status", read: { keeper.status })
      tree.text("spoiled", read: { "spoiled \(keeper.spoiled)\n" })
      tree.text("ctl", read: { "" }, write: { text throws(NodeError) in
        if text.utf8.starts(with: "take".utf8) { keeper.take() }
        else if text.utf8.starts(with: "grab".utf8) { try keeper.grab() }
        else if text.utf8.starts(with: "leave".utf8) { keeper.leave() }
        else if text.utf8.starts(with: "drop".utf8) { keeper.drop() }
        else { throw .invalid }
      })
      guard let export = start.export() else { Process.exit(code: 2) }
      try tree.serve(export)
      dispatcher.run()
    } catch { Process.exit(code: 1) }
  }
}
