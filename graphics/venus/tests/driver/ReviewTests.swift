// SPDX-License-Identifier: BSD-3-Clause

// Component review of Venus (docs/review.md, wave: graphics): one failing check for each finding
// that can be reached without a renderer. Each test says what is wrong, where, and what it expects once
// that is fixed. They fail on purpose until then.

import TDVenus
import Testing
import Venus

@testable import VenusDriver

/// A transport that keeps books: what it made and what was given back, and whether the driver's lock was held
/// while it blocked.
final class BookkeepingTransport: VenusTransport {
  var capset: [UInt8]
  var lockDepth = 0
  var waitsWithLockHeld = 0
  var live: [UInt32: (UnsafeMutableRawPointer, Int)] = [:]
  var liveSyncs: Set<UInt32> = []
  var next: UInt32 = 1
  var firstRegion: UnsafeMutableRawPointer?
  var failSubmits = false
  var onSubmit: (([UInt8]) -> Void)?

  init() {
    var c = [UInt8](repeating: 0, count: 160)
    c[0] = 1  // wire format 1
    let version: UInt32 = 1 << 22 | 3 << 12
    for i in 0..<4 { c[4 + i] = UInt8(truncatingIfNeeded: version >> (8 * UInt32(i))) }
    capset = c
  }

  func lock() { lockDepth += 1 }
  func unlock() { lockDepth -= 1 }
  func createSharedMemory(size: Int) throws(VenusLost) -> (resource: UInt32, address: UnsafeMutableRawPointer) {
    let p = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
    let id = next
    next += 1
    live[id] = (p, size)
    if firstRegion == nil { firstRegion = p }
    return (id, p)
  }
  func createBlob(id: UInt64, size: Int, flags: UInt32) throws(VenusLost) -> (resource: UInt32, address: UnsafeMutableRawPointer?) {
    throw VenusLost()
  }
  func release(resource: UInt32, address: UnsafeMutableRawPointer?, size: Int) {
    if let (p, _) = live.removeValue(forKey: resource) { p.deallocate() }
  }
  func createSync(_ initial: UInt64) throws(VenusLost) -> UInt32 {
    let id = next
    next += 1
    liveSyncs.insert(id)
    return id
  }
  func destroySync(_ id: UInt32) { liveSyncs.remove(id) }
  func readSync(_ id: UInt32) throws(VenusLost) -> UInt64 { 0 }
  func writeSync(_ id: UInt32, _ value: UInt64) throws(VenusLost) {}
  func submit(_ stream: [UInt8], timeline: UInt32, syncs: [(id: UInt32, value: UInt64)]) throws(VenusLost) {
    if failSubmits { throw VenusLost() }
    onSubmit?(stream)
  }
  func wait(_ syncs: [(id: UInt32, value: UInt64)], any: Bool, timeoutNanoseconds: UInt64) throws(VenusLost) -> Bool {
    if lockDepth > 0 { waitsWithLockHeld += 1 }
    return true
  }
  func pause(nanoseconds: UInt64) {}
  func exportVMO(resource: UInt32) -> UInt32? { nil }
  var canExportVMOs: Bool { false }
}

@Suite struct ReviewTests {
  /// Driver/Context.swift VenusContext.init, Ring.swift VenusRing.init: the context takes the reply stream's
  /// memory and the CPU sync, then the ring takes its memory; when the ring's creation is refused the init throws
  /// with `ring` unassigned, so the class never finishes initializing, its deinit never runs, and the reply
  /// memory, the sync and the ring's memory stay with the transport for good. Expected: all given back.
  @Test func aContextWhoseRingFailsToStartGivesBackWhatItTook() {
    let t = BookkeepingTransport()
    t.failSubmits = true
    var threw = false
    do { _ = try VenusContext(t) } catch { threw = true }
    #expect(threw)
    #expect(t.live.isEmpty, "shared memory left with the transport: \(t.live.count) regions")
    #expect(t.liveSyncs.isEmpty, "syncs left with the transport: \(t.liveSyncs.count)")
  }

  /// Driver/Driver.swift rendererWait (and every `call`): the transport's lock is held while the call's reply is
  /// waited for, and a fence wait is a call of up to a second. Any other thread's Vulkan command (a submit that
  /// would signal that very fence) stands behind the lock for that second, and the waiter, taking the lock again
  /// at once, may win it again. Expected: the blocking wait runs without the lock.
  @Test func aFenceWaitDoesNotHoldTheDriversLockWhileItBlocks() throws {
    let t = BookkeepingTransport()
    let context = try VenusContext(t, direct: true)
    let region = try #require(t.firstRegion)
    t.onSubmit = { _ in
      var e = VenusEncoder()
      Venus.vkWaitForFences_encodeReply(&e, VK_SUCCESS, nil, 0, nil, 1, 0)
      e.bytes.withUnsafeBytes { region.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }
    let r = rendererWait(context, nil, nil, 0, waitAll: 1, timeout: 0)
    #expect(r == VK_SUCCESS)
    #expect(t.waitsWithLockHeld == 0, "the transport blocked \(t.waitsWithLockHeld) time(s) with the driver's lock held")
  }
}
