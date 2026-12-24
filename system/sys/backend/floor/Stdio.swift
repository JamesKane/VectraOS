// SPDX-License-Identifier: BSD-3-Clause

// A child's descriptors, its parent's side (D46, td_stdio.h): each one a
// byte-stream ring in a Memory of its own, one way (the child reads it and
// this side writes, or the other way). The child sleeps on one Signal for
// all of them and this side on another; each side holds a Doorbell a
// descriptor on the other's, which rings its bit and, once let go, says
// that it has gone. Made for a program loaded and not yet started, whose
// floor attaches the other side (stdio.c). One writer per ring: whoever
// shares a terminal relays (rc).

import Ring
import TDNative

/// One of a child's descriptors. One thread at a time uses it.
@safe public final class ChildStream: @unchecked Sendable {
  public let fd: Int32
  /// The child reads it: this side writes.
  public let childReads: Bool
  let mapping: Mapping
  var ring: NativeRing
  /// What this side sleeps on, shared with the child's other descriptors,
  /// and which of them this is.
  let signal: SharedSignal
  let index: UInt32
  /// This side's Doorbell on the child's Signal; 0 once hung up.
  var bell: UInt64
  /// The child has gone, or has closed it.
  public private(set) var gone = false

  /// Makes the ring and the doorbells, and gives the child its side as
  /// `fd`, the `index`th of its descriptors.
  init(fd: Int32, childReads: Bool, index: UInt32, signal: SharedSignal, childSignal: borrowing Handle, child: Spawned,
       in block: inout StartupBuilder) throws(Status)
  {
    self.fd = fd
    self.childReads = childReads
    self.index = index
    self.signal = signal
    bell = 0
    let size = Int(TD_STDIO_RING_SIZE), slotSize = Int(TD_STDIO_SLOT_SIZE), slots = Int(TD_STDIO_SLOTS)
    let memory = try Memory.create(pages: UInt64(size) / 4096)
    mapping = try Mapping(memory, length: UInt64(size))
    let base = unsafe mapping.address
    guard unsafe NativeRing.create(base, size: size, slotSize: slotSize, count: slots, format: TD_STDIO_FORMAT,
                                   flags: RingLayout.byteStream),
      let ring = unsafe NativeRing(attaching: base, size: size, producer: childReads, slotSize: slotSize,
                                   format: TD_STDIO_FORMAT, flags: RingLayout.byteStream)
    else { throw .invalid }
    self.ring = ring
    func part(_ p: UInt32) -> UInt32 { td_stdio_arg(UInt32(fd), p) }
    let itsMemory = try child.give(memory.raw, rights: (Rights.mapRead | Rights.mapWrite | Rights.inspect).bits)
    block.add(HandleType.fd, argument: part(childReads ? TD_STDIO_MEMORY_IN : TD_STDIO_MEMORY_OUT), raw: itsMemory)
    // The child's copy is the only one left: its end is the child's.
    let itsBell = try Doorbell.create(signal: signal.handle, ring: td_stdio_ring(index), gone: td_stdio_gone(index))
    block.add(HandleType.fd, argument: part(TD_STDIO_BELL), raw: try child.give(itsBell.raw, rights: Rights.ring.bits))
    bell = try Doorbell.create(signal: childSignal, ring: td_stdio_ring(index), gone: td_stdio_gone(index)).release()
  }

  deinit { hangUp() }

  /// Takes what the Signal says of this descriptor: waiting until it says
  /// something or `deadline` passes, or with a deadline of 1 what it says now.
  func take(_ mask: UInt64, deadline: UInt64) throws(Status) {
    if try Signal.wait(signal.handle, mask: mask, deadline: deadline) & td_stdio_gone(index) != 0 { gone = true }
  }

  /// Whether the child has gone by now.
  func look() {
    if !gone { try? take(td_stdio_gone(index), deadline: 1) }
  }

  /// Sleeps for the ring as it says to, until `deadline`.
  func sleep(deadline: Int64) throws(Status) {
    defer { ring.endSleep() }
    guard !gone, ring.prepareSleep() else { return }
    // 0 and 1 mean something else to the kernel; both have passed.
    try take(td_stdio_ring(index) | td_stdio_gone(index), deadline: deadline == .max ? 0 : UInt64(max(deadline, 2)))
  }

  /// Whether the child sleeps on this ring: it is empty and the child reads
  /// it, or full and the child writes it.
  public var childSleeps: Bool {
    let line = childReads ? RingLayout.consumerLine : RingLayout.producerLine
    return unsafe NativeMemory.load32(mapping.address + line + RingLayout.waitingOffset, .acquiring) != 0
  }

  func ringChild(_ wake: Bool) { if wake, bell != 0 { _ = sys(Call.doorbell, DoorbellOp.ring, bell) } }

  /// Writes all of `bytes` (a descriptor the child reads), waiting while
  /// its ring is full; `revoked` if the child has gone or closed it, before
  /// this or while it waits.
  public func write(_ bytes: [UInt8], deadline: Int64 = .max) throws(Status) {
    guard childReads, bell != 0 else { throw .invalid }
    look()
    var done = 0
    while done < bytes.count {
      guard !gone, !ring.broken else { throw .revoked }
      let (written, wake) = unsafe bytes.withUnsafeBytes {
        unsafe ring.write(bytes: $0.baseAddress! + done, count: bytes.count - done)
      }
      ringChild(wake)
      done += written
      if written == 0 { try sleep(deadline: deadline) }
    }
  }

  /// Its end (a descriptor the child reads): the child reads its end
  /// after what was written.
  public func closeInput(deadline: Int64 = .max) throws(Status) {
    guard childReads, bell != 0 else { throw .invalid }
    while true {
      guard !gone, !ring.broken else { throw .revoked }
      let (done, wake) = ring.writeEnd()
      ringChild(wake)
      if done { return }
      try sleep(deadline: deadline)
    }
  }

  /// What was written to it and the child never read (a descriptor the
  /// child reads), and whether its end was among it, once: for a child that has ended, or has closed it. A
  /// slot it read only part of comes back whole; nothing is to be written
  /// after this.
  public func takeBack() -> (bytes: [UInt8], ended: Bool) {
    let size = Int(TD_STDIO_RING_SIZE)
    guard childReads, !ring.broken,
      var its = unsafe NativeRing(attaching: mapping.address, size: size, producer: false, slotSize: Int(TD_STDIO_SLOT_SIZE),
                                  format: TD_STDIO_FORMAT, flags: RingLayout.byteStream)
    else { return ([], false) }
    var buffer = [UInt8](repeating: 0, count: size)
    let (got, ended, _) = unsafe buffer.withUnsafeMutableBytes { unsafe its.read(bytes: $0.baseAddress!, max: size) }
    return (Array(buffer[..<got]), ended)
  }

  /// What the child wrote next (a descriptor it writes), up to `max`
  /// bytes, waiting until some come (`timedOut` at `deadline`): empty at
  /// its end, or once the child has gone and what it wrote has been read.
  public func read(max: Int = 4096, deadline: Int64 = .max) throws(Status) -> [UInt8] {
    guard !childReads, bell != 0 else { throw .invalid }
    var buffer = [UInt8](repeating: 0, count: max)
    while true {
      let last = gone  // so nothing comes after what this reads
      let (got, ended, wake) = unsafe buffer.withUnsafeMutableBytes { unsafe ring.read(bytes: $0.baseAddress!, max: max) }
      ringChild(wake)
      if got > 0 || ended || ring.broken || last { return Array(buffer[..<got]) }
      try sleep(deadline: deadline)
    }
  }

  /// Everything the child writes to it, until its end.
  public func readAll(deadline: Int64 = .max) throws(Status) -> [UInt8] {
    var out: [UInt8] = []
    while true {
      let chunk = try read(deadline: deadline)
      if chunk.isEmpty { return out }
      out += chunk
    }
  }

  /// This side's end of it: a child reading it reads its end, after what
  /// was written; one writing it finds its reader gone.
  public func hangUp() {
    if bell != 0 { _ = Handle(raw: bell) }  // dropped: closed
    bell = 0
  }
}

/// A Signal the descriptors of one child share, open while one of them is.
final class SharedSignal: @unchecked Sendable {
  let handle: Handle
  init() throws(Status) { handle = try Signal.create() }
}

/// A child's descriptors: by default stdin (fd 0, which the child reads)
/// and stdout (fd 1, which it writes; its stderr goes there too).
@safe public final class ChildStdio: @unchecked Sendable {
  public let streams: [ChildStream]

  /// Makes each descriptor in `descriptors` for `child`, which is loaded
  /// and not started, and adds its parts to `block`, its startup. `invalid`
  /// for more than 16, a number past 63 or one given twice.
  public init(for child: Spawned, in block: inout StartupBuilder,
              descriptors: [(fd: Int32, childReads: Bool)] = [(0, true), (1, false)]) throws(Status)
  {
    // In the order of their numbers, which gives each its bits.
    var sorted: [(fd: Int32, childReads: Bool)] = []
    for d in descriptors {
      var at = 0
      while at < sorted.count, sorted[at].fd < d.fd { at += 1 }
      guard d.fd >= 0, d.fd < Int32(TD_STDIO_FD_LIMIT), at == sorted.count || sorted[at].fd != d.fd else { throw .invalid }
      sorted.insert(d, at: at)
    }
    guard sorted.count <= Int(TD_STDIO_FDS) else { throw .invalid }
    var streams: [ChildStream] = []
    if !sorted.isEmpty {
      let mine = try SharedSignal(), its = try Signal.create()
      block.add(HandleType.fd, argument: td_stdio_arg(0, TD_STDIO_SIGNAL),
                raw: try child.give(its.raw, rights: (Rights.wait | Rights.raise).bits))
      for i in 0..<sorted.count {
        streams.append(try ChildStream(fd: sorted[i].fd, childReads: sorted[i].childReads, index: UInt32(i), signal: mine,
                                       childSignal: its, child: child, in: &block))
      }
    }
    self.streams = streams
  }

  /// Descriptor `fd`, if the child was given it.
  public func stream(_ fd: Int32) -> ChildStream? {
    for s in streams where s.fd == fd { return s }
    return nil
  }

  /// The child has gone, or closed its stdout (or its first descriptor,
  /// without one), as the last use of it found.
  public var gone: Bool { (stream(1) ?? streams.first)?.gone ?? true }

  // stdin's and stdout's.

  public func write(_ bytes: [UInt8], deadline: Int64 = .max) throws(Status) {
    guard let s = stream(0) else { throw .invalid }
    try s.write(bytes, deadline: deadline)
  }

  public func closeInput(deadline: Int64 = .max) throws(Status) {
    guard let s = stream(0) else { throw .invalid }
    try s.closeInput(deadline: deadline)
  }

  public func read(max: Int = 4096, deadline: Int64 = .max) throws(Status) -> [UInt8] {
    guard let s = stream(1) else { throw .invalid }
    return try s.read(max: max, deadline: deadline)
  }

  public func readAll(deadline: Int64 = .max) throws(Status) -> [UInt8] {
    guard let s = stream(1) else { throw .invalid }
    return try s.readAll(deadline: deadline)
  }
}
