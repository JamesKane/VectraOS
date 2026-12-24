// SPDX-License-Identifier: BSD-3-Clause

// The pages a USB host controller shares with its driver (xhci's rings
// and contexts, ehci's schedules and transfer descriptors): 4 KiB each,
// through its Stream, taken sixteen at a time (each allocation is a mapping,
// of which a program has a few hundred), given back when a device leaves and handed to the
// next.

import DriverHost
import Sys

/// A page the controller reaches: its address here and the controller's.
struct Page {
  let address: UInt
  let bus: UInt64

  func load32(_ o: Int) -> UInt32 { unsafe UnsafeRawPointer(bitPattern: address + UInt(o))!.load(as: UInt32.self) }
  func load64(_ o: Int) -> UInt64 { unsafe UnsafeRawPointer(bitPattern: address + UInt(o))!.load(as: UInt64.self) }
  func store32(_ o: Int, _ v: UInt32) {
    unsafe UnsafeMutableRawPointer(bitPattern: address + UInt(o))!.storeBytes(of: v, as: UInt32.self)
  }
  func store64(_ o: Int, _ v: UInt64) {
    unsafe UnsafeMutableRawPointer(bitPattern: address + UInt(o))!.storeBytes(of: v, as: UInt64.self)
  }
  func bytes(_ o: Int, _ n: Int) -> [UInt8] {
    guard n > 0 else { return [] }
    return unsafe Array(UnsafeRawBufferPointer(start: UnsafeRawPointer(bitPattern: address + UInt(o))!, count: n))
  }
  /// `b` at offset `o`.
  func write(_ o: Int, _ b: [UInt8]) {
    guard !b.isEmpty else { return }
    b.withUnsafeBytes { unsafe UnsafeMutableRawPointer(bitPattern: address + UInt(o))!.copyMemory(from: $0.baseAddress!, byteCount: b.count) }
  }
  func zero() { unsafe UnsafeMutableRawPointer(bitPattern: address)!.initializeMemory(as: UInt8.self, repeating: 0, count: 4096) }
}

/// Pages handed out and taken back, so a device that leaves gives its
/// pages to the next.
final class Pages {
  static let run = 16
  let memory: DMAMemory
  var free: [Page] = []
  private(set) var count = 0

  init(_ memory: DMAMemory) { self.memory = memory }

  /// Where the pages end that it has: above every address the controller is given now.
  func reach() throws(Status) -> UInt64 {
    try fill()
    return free.reduce(0) { max($0, $1.bus + 4096) }
  }

  func take() throws(Status) -> Page {
    try fill()
    count += 1
    let p = free.removeLast()
    p.zero()
    return p
  }

  private func fill() throws(Status) {
    guard free.isEmpty else { return }
    let a = try unsafe memory.allocate(bytes: Self.run * 4096)
    for i in (0..<Self.run).reversed() { unsafe free.append(Page(address: UInt(bitPattern: a.pointer) + UInt(i * 4096), bus: a.bus + UInt64(i * 4096))) }
  }

  func give(_ p: Page) { free.append(p) }
}
