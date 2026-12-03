// SPDX-License-Identifier: BSD-3-Clause

// A session's port (D207 points 2 and 3): its ring pair and its pool. The
// pool is VMOs the client registered, each mapped once; a buffer is the
// client's until it submits it and the host's until its completion, and
// the host never holds a buffer the client may write. Everything here is
// used under the session's lock.

import IPC
import Node
import Ring
import Sys

public enum PortRole: Sendable {
  /// Bitstream going in to a decoder, frames going in to an encoder.
  case input
  /// Frames coming out of a decoder, bitstream coming out of an encoder.
  case output

  public var name: String { self == .input ? "in" : "out" }
}

/// One VMO of a pool, mapped.
public final class PoolBuffer {
  public let vmo: Handle
  let mapping: Mapping
  public let size: Int
  /// With the host, between a submit and its completion.
  var host = false

  init(vmo: consuming Handle, mapping: consuming Mapping, size: Int) {
    self.vmo = vmo
    self.mapping = mapping
    self.size = size
  }

  func region(_ offset: Int, _ length: Int) -> UnsafeMutableRawBufferPointer {
    unsafe UnsafeMutableRawBufferPointer(start: mapping.address + offset, count: length)
  }
}

/// A buffer the client submitted and the engine hasn't finished with.
struct Held {
  var buffer: Int
  var offset: Int
  var length: Int
  var flags: UInt32
  var tag: UInt64
  /// Given to an engine that works by itself (`SessionEngine.submit`), which has not returned it.
  var queued = false
}

/// What the client attached as the rings.
final class PortRings {
  let mapping: Mapping
  var sq: NativeRing
  var cq: NativeRing
  let serverBell: Handle
  let clientBell: Handle
  let sqSlots: Int
  let cqSlots: Int
  var watch: UInt64 = 0
  let dispatcher: IPCDispatcher

  init(mapping: consuming Mapping, sq: consuming NativeRing, cq: consuming NativeRing, serverBell: consuming Handle,
       clientBell: consuming Handle, sqSlots: Int, cqSlots: Int, dispatcher: IPCDispatcher) {
    self.mapping = mapping
    self.sq = sq
    self.cq = cq
    self.serverBell = serverBell
    self.clientBell = clientBell
    self.sqSlots = sqSlots
    self.cqSlots = cqSlots
    self.dispatcher = dispatcher
  }
}

/// The timeline's counter, the client's, which the host adds to.
final class TimelineBox {
  let counter: Handle
  init(_ counter: consuming Handle) { self.counter = counter }
}

final class VideoPort {
  let role: PortRole
  var rings: PortRings?
  var pool: [PoolBuffer] = []
  var held: [Held] = []
  /// Counts, for the status.
  var submitted: UInt64 = 0
  var completed: UInt64 = 0
  var refused: UInt64 = 0

  /// The most buffers a pool holds.
  static let maxPool = 64
  /// The most slots a ring has.
  static let maxSlots = 256

  init(_ role: PortRole) { self.role = role }

  /// The bytes of a held buffer.
  func bytes(_ h: Held) -> UnsafeMutableRawBufferPointer { unsafe pool[h.buffer].region(h.offset, h.length) }

  /// Every buffer of the pool is at least `size` bytes, and there are at least `count`.
  func poolHolds(count: Int, size: Int) -> Bool {
    guard pool.count >= count else { return false }
    for b in pool where b.size < size { return false }
    return true
  }

  /// Whether `bell` rang since it was last cleared, clearing it. A side
  /// about to sleep asks this after saying so (`prepareSleep`): a ring
  /// that came between its last look and the announcement left the counter
  /// positive, so the next ring wouldn't wake the dispatcher.
  static func rungMeanwhile(_ bell: borrowing Handle) -> Bool {
    guard let rung = try? Counter.read(bell), rung > 0 else { return false }
    try? Counter.add(bell, -rung)
    return true
  }

  /// A completion published on the port's completion ring, and the client's
  /// doorbell rung if it sleeps. The room was reserved when the slot was
  /// taken, so it is there.
  func publish(_ c: Completion) {
    completed &+= 1
    guard let r = rings else { return }
    guard r.cq.space() > 0 else { return }
    c.bytes.withUnsafeBytes { unsafe r.cq.slot(0).copyMemory(from: $0.baseAddress!, byteCount: VideoRing.slotSize) }
    if r.cq.publish(1) { try? Counter.add(r.clientBell, 1) }
  }
}
