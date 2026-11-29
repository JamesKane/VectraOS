// SPDX-License-Identifier: BSD-3-Clause

// USB mass storage on the bus (xhci(3)): a stick's bulk pipes as the
// Bulk-Only Transport's transport, and the requests sd(3)'s disk makes of
// it. The bus's thread owns the controller, so it runs them too: a request
// is queued from any thread, the bus is woken, and its loop runs one piece
// of the oldest request (at most 64 KiB, one SCSI command) between the
// events it handles, so a long read doesn't hold up a keyboard.

import Sys

/// A stick's bulk pipes and class requests (USB-IF, Mass Storage Class
/// Bulk-Only Transport 1.0 §3 and §5.3).
final class MassTransport<Host: USBHost>: BulkTransport {
  let host: Host
  let slot: Host.Slot
  let inPipe: Int, outPipe: Int
  let inAddress: UInt8, outAddress: UInt8
  let interface: UInt8
  /// How long a transfer may wait: 5 s, more for a command that flushes.
  var timeout: Int64 = 5_000_000_000

  init(_ host: Host, _ slot: Host.Slot, inPipe: Int, outPipe: Int, inAddress: UInt8, outAddress: UInt8,
       interface: UInt8) {
    self.host = host
    self.slot = slot
    self.inPipe = inPipe
    self.outPipe = outPipe
    self.inAddress = inAddress
    self.outAddress = outAddress
    self.interface = interface
  }

  func send(_ bytes: [UInt8]) -> BulkResult { host.bulkOut(slot, pipe: outPipe, bytes, timeout: timeout) }

  func receive(_ count: Int) -> (BulkResult, [UInt8]) {
    host.bulkIn(slot, pipe: inPipe, count: count, timeout: timeout)
  }

  func clearHalt(in isIn: Bool) -> Bool {
    (try? host.control(slot, .clearEndpointHalt(address: isIn ? inAddress : outAddress))) != nil
  }

  func massStorageReset() -> Bool { (try? host.control(slot, .massStorageReset(interface: interface))) != nil }

  func pause(milliseconds: Int) { sleep(until: Clock.monotonic() + Int64(milliseconds) * 1_000_000) }
}

/// A request of sd(3)'s: sectors read into or written from a buffer that is
/// the disk's alone until `finish`, or a flush. `finish` is called once,
/// from the bus's thread or from the thread that submitted it if the stick
/// is gone.
@safe final class MassRequest: @unchecked Sendable {
  enum Kind { case read, write, flush }

  let kind: Kind
  let sector: UInt64
  private let buffer: UnsafeMutableRawBufferPointer
  /// The buffer's length, and the bytes done so far.
  let count: Int
  var done = 0
  let finish: (SCSIError?) -> Void

  @unsafe init(_ kind: Kind, sector: UInt64, buffer: UnsafeMutableRawBufferPointer,
               finish: @escaping (SCSIError?) -> Void) {
    self.kind = kind
    self.sector = sector
    unsafe self.buffer = buffer
    count = buffer.count
    self.finish = finish
  }

  /// `bytes` at `offset` in the buffer.
  func store(_ bytes: [UInt8], at offset: Int) {
    guard offset >= 0, offset + bytes.count <= count, !bytes.isEmpty else { return }
    bytes.withUnsafeBytes { unsafe buffer.baseAddress!.advanced(by: offset).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
  }

  /// `length` bytes of the buffer from `offset`.
  func bytes(at offset: Int, count length: Int) -> [UInt8] {
    guard offset >= 0, length > 0, offset + length <= count else { return [] }
    return unsafe Array(UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + length)]))
  }
}

/// What the driver's sd(3) glue holds of a stick.
protocol MassStorage: AnyObject, Sendable {
  /// `VENDOR PRODUCT`, as INQUIRY gave it.
  var name: String { get }
  var sectors: UInt64 { get }
  var sectorSize: Int { get }
  var readOnly: Bool { get }
  func submit(_ request: MassRequest)
  /// Counters for the status.
  var summary: String { get }
}

/// What takes a stick when it appears and lets it go.
protocol MassSink: AnyObject {
  /// A stick that was probed: whether it was taken (false: there is no
  /// room for it).
  func appeared(_ storage: MassStorage) -> Bool
  func gone(_ storage: MassStorage)
}

final class MassUnit<Host: USBHost>: MassStorage, @unchecked Sendable {
  let host: Host
  let transport: MassTransport<Host>
  let disk: SCSIDisk<MassTransport<Host>>
  let lock = Lock()
  var queue: [MassRequest] = []
  var dead = false
  var reads = 0, writes = 0, flushes = 0, failures = 0

  init(_ host: Host, _ transport: MassTransport<Host>, _ disk: SCSIDisk<MassTransport<Host>>) {
    self.host = host
    self.transport = transport
    self.disk = disk
  }

  var name: String { disk.name }
  var sectors: UInt64 { disk.sectors }
  var sectorSize: Int { disk.sectorSize }
  var readOnly: Bool { lock.withLock { disk.readOnly } }

  var hasWork: Bool { lock.withLock { !queue.isEmpty } }

  var summary: String {
    lock.withLock {
      "reads \(reads), writes \(writes), flushes \(flushes), failures \(failures), resets \(disk.bot.resets), "
        + "halts cleared \(disk.bot.halts), phase errors \(disk.bot.phaseErrors), invalid statuses \(disk.bot.invalid)"
        + (dead ? ", gone" : "")
    }
  }

  func submit(_ request: MassRequest) {
    let refused = lock.withLock { () -> Bool in
      if dead { return true }
      queue.append(request)
      return false
    }
    if refused { request.finish(.gone) } else { host.wake() }
  }

  /// One piece of the oldest request, on the bus's thread.
  func serveOne() {
    guard let r = lock.withLock({ queue.first }) else { return }
    let size = disk.sectorSize
    var failure: SCSIError?
    var finished = true
    switch r.kind {
    case .read, .write:
      let n = min((r.count - r.done) / size, disk.chunkSectors)
      let sector = r.sector + UInt64(r.done / size)
      if n < 1 {
        failure = .invalid
      } else if r.kind == .read {
        do throws(SCSIError) {
          let data = try disk.read(sector: sector, count: n)
          r.store(data, at: r.done)
          r.done += data.count
          finished = r.done >= r.count
        } catch {
          failure = error
        }
      } else {
        do throws(SCSIError) {
          let bytes = r.bytes(at: r.done, count: n * size)
          try disk.write(sector: sector, bytes)
          r.done += bytes.count
          finished = r.done >= r.count
        } catch {
          failure = error
        }
      }
    case .flush:
      transport.timeout = 20_000_000_000
      do throws(SCSIError) { try disk.flush() } catch { failure = error }
      transport.timeout = 5_000_000_000
    }
    guard failure != nil || finished else { return }
    lock.withLock {
      queue.removeFirst()
      switch r.kind {
      case .read: reads += 1
      case .write: writes += 1
      case .flush: flushes += 1
      }
      if failure != nil { failures += 1 }
    }
    if failure == .gone { removed() }
    r.finish(failure)
  }

  /// The stick is gone: every request waiting fails, and so does each one
  /// after.
  func removed() {
    let waiting = lock.withLock { () -> [MassRequest] in
      dead = true
      let q = queue
      queue = []
      return q
    }
    for r in waiting { r.finish(.gone) }
  }
}
