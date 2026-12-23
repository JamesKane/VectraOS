// SPDX-License-Identifier: BSD-3-Clause

// A driver host's device (architecture §9, pci(3)): exactly the handles for
// one PCI function, which the bus manager derives a lease for and hands
// over in the startup block, with a line that describes them
// (`GrantedFunction`): a Window over its configuration space and one over
// each memory BAR, its Stream (its DMA identity), and its Line, a message
// line the manager has written into the device already, or its pin's. No
// handle here names another device, and all of them end with the lease.
//
// croi/ holds the same API over Croi's objects, for the host build
// (system/sys/host) until the hosted Sys runs on Athanor's core.

import Sys

/// What a window covers.
public struct ResourceInfo {
  public var base: UInt64
  public var size: UInt64
}

/// The names Croi's statuses have for a driver's errors, and Athanor's not:
/// each the nearest the kernel answers. A device's own failure has none.
extension Status {
  public static var notSupported: Status { .unsupported }
  public static var notFound: Status { .invalid }
  public static var outOfRange: Status { .invalid }
  public static var io: Status { .other }
}

/// Lines on a pin that several functions of this program share: the
/// manager hands one Line to an interrupt, with the first of them. Kept for
/// the program's life.
enum SharedLines {
  static let lock = Lock()
  nonisolated(unsafe) static var lines: [(number: UInt64, raw: UInt64)] = []

  static func add(_ number: UInt64, _ line: consuming Handle) {
    let raw = line.release()
    lock.withLock { lines.append((number, raw)) }
  }

  /// `busy`: another program holds it.
  static func line(_ number: UInt64) throws(Status) -> Handle {
    let raw = lock.withLock { () -> UInt64? in lines.first { $0.number == number }?.raw }
    guard let raw else { throw .busy }
    return try DeviceResources.copy(line: raw)
  }
}

/// A driver host's device: the handles it was started with, taken by their
/// info words (`Startup.current.take`).
public struct DeviceResources: ~Copyable {
  /// What the manager said of the function.
  public let function: GrantedFunction
  var windows: [(index: Int, handle: UInt64)] = []
  var config: UInt64 = 0
  var line: UInt64 = 0
  var stream: UInt64 = 0
  /// A platform device's Lines after its first.
  var more: [UInt64] = []

  /// The functions this program was handed.
  public static var functions: [GrantedFunction] { GrantedFunction.all(Startup.current.names) }

  /// The one function a driver host is started for. With none, nothing is
  /// granted: every use of it is `notFound`.
  public init(take: (UInt32) -> UInt64?) {
    self.init(Self.functions.first ?? GrantedFunction(requester: 0, vendor: 0xFFFF, device: 0xFFFF, classCode: 0), take: take)
  }

  /// One function of a program that was handed several (`functions`). Take
  /// every function whose interrupt may be a shared pin's before asking one
  /// for its `interrupt`: the Line comes with the first.
  public init(_ f: GrantedFunction, take: (UInt32) -> UInt64? = { Startup.current.take($0)?.release() }) {
    function = f
    HostNotice.listen(take)
    let at = UInt32(f.index)
    for b in f.bars {
      if let h = take(HandleType.info(HandleType.pciBar, at << 3 | UInt32(b.bar))) { windows.append((b.bar, h)) }
    }
    config = take(HandleType.info(HandleType.pciConfig, at)) ?? 0
    stream = take(HandleType.info(HandleType.pciStream, at)) ?? 0
    line = take(HandleType.info(HandleType.pciLine, at)) ?? 0
    if !f.path.isEmpty {
      for k in f.more.indices { more.append(take(HandleType.info(HandleType.pciLine, at | UInt32(k + 1) << 13)) ?? 0) }
      return
    }
    if case .wired(let number, _) = f.interrupt, line != 0 {
      SharedLines.add(number, Handle(raw: line))
      line = 0
    }
  }

  deinit {
    for w in windows { close(raw: w.handle) }
    if config != 0 { close(raw: config) }
    if line != 0 { close(raw: line) }
    if stream != 0 { close(raw: stream) }
    for l in more where l != 0 { close(raw: l) }
  }

  /// Whether its interrupt is a message (MSI-X or MSI): the device's own,
  /// never lost, and with no cause to read.
  public var hasMSI: Bool {
    if case .message = function.interrupt { return line != 0 }
    return false
  }

  /// The device's DMA identity (Croi's BTI), which the caller owns from
  /// then on: `PinnedMemory` takes it.
  public mutating func takeBTI() -> Handle? {
    guard stream != 0 else { return nil }
    let h = Handle(raw: stream)
    stream = 0
    return h
  }

  /// The pin's interrupt number, if that is what it has.
  public func interruptNumber() throws(Status) -> UInt32 {
    guard case .wired(let number, _) = function.interrupt else { throw .notFound }
    return UInt32(truncatingIfNeeded: number)
  }

  /// The device's Line, to wait for through an `InterruptPort` or an
  /// `InterruptThread`: a handle of the caller's. `busy` for a pin another
  /// program was handed.
  public func interrupt() throws(Status) -> Handle {
    if case .wired(let number, _) = function.interrupt, function.path.isEmpty { return try SharedLines.line(number) }
    guard line != 0 else { throw .notFound }
    return try Self.copy(line: line)
  }

  /// How many interrupts a platform device was handed.
  public var interruptCount: Int { line == 0 ? 0 : 1 + more.count }

  /// A platform device's interrupt `index`, in its resources' order, as
  /// `interrupt()` is the first.
  public func interrupt(at index: Int) throws(Status) -> Handle {
    if index == 0 { return try interrupt() }
    guard index > 0, index <= more.count, more[index - 1] != 0 else { throw .notFound }
    return try Self.copy(line: more[index - 1])
  }

  /// A handle of its own to the Line `raw`.
  static func copy(line raw: UInt64) throws(Status) -> Handle {
    let h = Handle(raw: raw)  // still the owner's
    let copy: Result<UInt64, Status>
    do throws(Status) { copy = .success(try h.duplicate(.grant | .inspect | .wait).release()) } catch { copy = .failure(error) }
    _ = h.release()
    return Handle(raw: try copy.get())
  }

  /// The BARs it may use.
  public var barIndices: [Int] { windows.map { $0.index } }

  /// What BAR `index`'s window covers.
  public func bar(_ index: Int) throws(Status) -> ResourceInfo {
    guard let b = function.bars.first(where: { $0.bar == index }) else { throw .notFound }
    return ResourceInfo(base: b.base, size: b.size)
  }

  /// Calls `body` with BAR `index`'s Window, which stays this value's.
  public func borrowedBAR<R: ~Copyable>(_ index: Int, _ body: (borrowing Handle) throws(Status) -> R) throws(Status) -> R {
    guard let raw = windows.first(where: { $0.index == index })?.handle else { throw .notFound }
    return try borrowed(raw, body)
  }

  /// BAR `index` mapped, as device registers are. `extent`, if more than
  /// the BAR's size, is how far from its base the registers reach within
  /// the pages mapped.
  public func map(bar index: Int, extent: Int = 0) throws(Status) -> Registers {
    let b = try bar(index)
    return try borrowedBAR(index) { (h: borrowing Handle) throws(Status) in
      try Registers.map(window: h, base: b.base, size: b.size, extent: extent)
    }
  }

  /// The function's configuration space, mapped.
  public func mapConfig() throws(Status) -> Registers {
    guard config != 0 else { throw .notFound }
    return try borrowed(config) { (h: borrowing Handle) throws(Status) in
      try Registers.map(window: h, base: 0, size: 4096)
    }
  }

  func borrowed<R: ~Copyable>(_ raw: UInt64, _ body: (borrowing Handle) throws(Status) -> R) throws(Status) -> R {
    let h = Handle(raw: raw)  // still owned by the DeviceResources
    let result: Result<R, Status>
    do throws(Status) { result = .success(try body(h)) } catch { result = .failure(error) }
    _ = h.release()
    return try result.get()
  }

  /// Whether this program reaches nothing past what it was handed for the
  /// function: the root lease is refused it, a window is no lease to mint
  /// one from, and none maps a page past its own.
  public func confined() -> Bool {
    guard config != 0 || !function.path.isEmpty, sys(Call.lease, LeaseOp.root).status == UInt64(Status.noRights.rawValue),
      config == 0 || sys(Call.lease, LeaseOp.window, config, 0, 4096).status != 0,
      config == 0 || sys(Call.vmMap, Process.own, config, 4096, 4096, 0, Prot.read).status != 0
    else { return false }
    for w in windows {
      guard let b = try? bar(w.index) else { return false }
      let pages = ((b.base + b.size + 4095) & ~4095) - (b.base & ~4095)
      guard sys(Call.vmMap, Process.own, w.handle, pages, 4096, 0, Prot.read).status != 0,
        sys(Call.lease, LeaseOp.window, w.handle, pages, 4096).status != 0
      else { return false }
    }
    return true
  }
}

extension Registers {
  /// The registers a Window covers: [`base`, `base` + `size`), the Window
  /// over their pages. `extent` as `DeviceResources.map(bar:)` says.
  public static func map(window: borrowing Handle, base: UInt64, size: UInt64, extent: Int = 0) throws(Status) -> Registers {
    let offset = Int(base & 4095)
    let length = (offset + Int(size) + 4095) & ~4095
    let reach = max(Int(size), extent)
    guard offset + reach <= length else { throw .outOfRange }
    return Registers(try Mapping(window, length: UInt64(length)), offset: offset, size: reach, physical: base)
  }
}

/// A Line waited for with a Wait_Set of its own. Each wait ends with one
/// firing; a pin's interrupt stays masked from then until `ack`.
///
/// Make it once the device is quiet, or reset: the line is bound before the
/// driver starts, so a pin that an earlier host left standing has fired by
/// then. That is taken back here, and nothing is lost by it: a pin the device
/// still holds fires again.
public struct InterruptPort: ~Copyable {
  let line: Handle
  let set: Handle
  /// What `wake` raises.
  let bell: Handle

  public init(_ interrupt: consuming Handle) throws(Status) {
    let set = try WaitSet.create()
    let bell = try Signal.create()
    if try !Line.detail(interrupt).message { try Line.ack(interrupt) }
    try WaitSet.watch(set, interrupt, mask: 1, cookie: 1)
    try WaitSet.watch(set, bell, mask: 1, cookie: 2)
    line = interrupt
    self.set = set
    self.bell = bell
  }

  /// Waits until it fires or `deadline` (timedOut); when it fired.
  public func wait(deadline: Int64 = .max) throws(Status) -> Int64 {
    while try waitKey(deadline: deadline) != 1 {}
    return Int64(bitPattern: try Line.info(line).time)
  }

  /// Waits until it fires, or another thread's `wake`, or `deadline`
  /// (timedOut): 1 for the interrupt, 2 for a wake. `revoked` once the
  /// device has been taken back.
  public func waitKey(deadline: Int64 = .max) throws(Status) -> UInt64 {
    var events = Events()
    while true {
      try WaitSet.wait(set, into: &events, deadline: kernelDeadline(deadline))
      var woken = false
      for i in 0..<events.count {
        if events.cookie(i) == 1 {
          guard !events.died(i) else { throw .revoked }
          return 1
        }
        woken = true
      }
      if woken, (try? Signal.wait(bell, mask: 1, deadline: 1)) != nil { return 2 }
    }
  }

  /// Ends a wait that has none to end it, or the next one at once, from any
  /// thread.
  public func wake() { try? Signal.raise(bell, 1) }

  /// Takes the event back and re-arms a pin's interrupt: before the
  /// device's state is read for a message, after its cause is cleared for
  /// a pin.
  public func ack() throws(Status) { try Line.ack(line) }
}

/// A deadline as the kernel takes it: 0 is none, and 1 a poll.
func kernelDeadline(_ d: Int64) -> UInt64 { d == .max ? 0 : UInt64(max(d, 1)) }

/// A device's interrupt served on a thread of its own. Each wait ends when
/// it fires, or, where `lossy` says an interrupt can be lost (PCI's INTx, a
/// shared line), after 50 ms (a poll); a device's own message can't, and
/// its thread sleeps until there is something to serve. `next`, when it
/// gives a time, ends one sooner. `serve` is told whether it fired, and
/// acks it with `ack` where the device needs (before or after reading the
/// cause). The counts are a status's `interrupts` and `polls`. The thread
/// ends when the device is taken back.
public final class InterruptThread: @unchecked Sendable {
  let lock = Lock()
  var fired = 0, polled = 0

  /// How many waits ended with the interrupt, and how many timed out.
  public var counts: (interrupts: Int, polls: Int) { lock.withLock { (fired, polled) } }

  public init(_ irq: borrowing Handle, lossy: Bool, next: @escaping @Sendable () -> Int64? = { nil },
              serve: @escaping @Sendable (_ fired: Bool, _ ack: () -> Void) -> Void) throws(Status)
  {
    let line = try irq.duplicate(.inspect | .wait)
    let set = try WaitSet.create()
    try WaitSet.watch(set, line, mask: 1, cookie: 1)
    let lineRaw = line.release(), setRaw = set.release()
    _ = try Thread.spawn { [self] in
      let line = Handle(raw: lineRaw), set = Handle(raw: setRaw)
      while true {
        var deadline = lossy ? Clock.monotonic() + 50_000_000 : .max
        if let due = next() { deadline = min(deadline, due) }
        var events = Events()
        var interrupted = true
        do throws(Status) {
          try WaitSet.wait(set, into: &events, deadline: kernelDeadline(deadline))
          if events.count > 0, events.died(0) { return }
        } catch {
          guard error == .timedOut || error == .wouldBlock else { return }
          interrupted = false
        }
        lock.withLock { if interrupted { fired += 1 } else { polled += 1 } }
        serve(interrupted) { try? Line.ack(line) }
      }
    }.release()
  }
}

/// A PCI function's interrupt for its driver: the message line the manager
/// gave it (vector 0, enabled in the device, INTx off), else its pin's,
/// turned on.
public final class PCIInterrupt: @unchecked Sendable {
  public let handle: Handle
  /// It is a message's.
  public let msix: Bool

  public init(_ resources: borrowing DeviceResources, config: borrowing Registers) throws(Status) {
    handle = try resources.interrupt()
    msix = resources.hasMSI
    if !msix { config.store16(4, config.load16(4) & ~UInt16(0x400)) }
  }
}
