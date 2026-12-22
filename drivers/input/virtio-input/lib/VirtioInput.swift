// SPDX-License-Identifier: BSD-3-Clause

// A virtio input device (Virtual I/O Device 1.2 §5.8): its name and what
// it reports, and its event queue, whose 8-byte buffers (le16 type, le16
// code, le32 value: evdev's codes) the device writes and `drain` reads and
// posts again.

import DriverHost
import Sys
import Virtio

public struct InputEvent: Equatable, Sendable {
  public static let sync: UInt16 = 0, key: UInt16 = 1, relative: UInt16 = 2, absolute: UInt16 = 3
  public var type: UInt16
  public var code: UInt16
  public var value: Int32
}

@safe public final class VirtioInput: @unchecked Sendable {
  static let buffers = 64

  public let pci: PCIDevice
  public let features: UInt64
  public let identity: Input.Identity
  /// An absolute device's axes, ABS_X and ABS_Y.
  public let xRange: ClosedRange<Int32>?, yRange: ClosedRange<Int32>?
  /// nil where its pin's interrupt couldn't be had (`interruptFailure`): the
  /// device is then looked at now and then.
  public let interrupt: PCIInterrupt?
  public let interruptFailure: Status?
  /// The event queue's buffers.
  public private(set) var size = 0

  let isr: BARWindow
  let memory: PinnedMemory
  var queue: SplitQueue?
  var offset = 0
  var events: UInt = 0
  var eventsBus: UInt64 = 0

  /// Opens the device and asks what it is. Nothing is posted yet.
  public init(_ resources: inout DeviceResources) throws(Status) {
    guard let bti = resources.takeBTI() else { throw Status.notFound }
    pci = try PCIDevice(resources)
    guard pci.notify != nil, let isr = pci.isr else { throw Status.notSupported }
    self.isr = isr
    var irq: PCIInterrupt?, failure: Status?
    do throws(Status) { irq = try pci.interrupt(resources) } catch { failure = error }
    interrupt = irq
    interruptFailure = failure
    do throws(VirtioError) { features = try pci.device.negotiate(0) } catch { throw Status.notSupported }
    identity = Input.identity(pci.device)
    xRange = Input.absRange(pci.device, axis: 0)
    yRange = Input.absRange(pci.device, axis: 1)
    memory = PinnedMemory(bti: bti)
  }

  /// Whether it reports keys and no motion.
  public var isKeyboard: Bool { reports(1) && !isPointer }
  /// Whether it is a mouse or a tablet.
  public var isPointer: Bool { reports(2) || isTablet }
  public var isTablet: Bool { reports(3) }
  func reports(_ type: UInt8) -> Bool { identity.eventTypes.contains(type) }

  /// Posts every buffer and turns the device on.
  public func start() throws(Status) {
    let device = pci.device
    size = device.queueSize(most: Self.buffers, [0])
    let made = try device.makeQueue(0, size: size, memory: memory, vector: interrupt?.vector ?? Device<BARWindow>.noVector)
    let region = try unsafe memory.allocate(bytes: 8 * size)
    events = unsafe UInt(bitPattern: region.pointer)
    eventsBus = unsafe region.bus
    for i in 0..<size { guard post(made.queue, i) else { throw Status.noResources } }
    (queue, offset) = made
    device.set(status: device.status | DeviceStatus.driverOK)
    pci.notify(queue: 0, offset: offset)
  }

  func post(_ queue: SplitQueue, _ slot: Int) -> Bool {
    queue.submit([Buffer(address: eventsBus + UInt64(8 * slot), length: 8, deviceWrites: true)]) != nil
  }

  /// Lowers its pin's line, if that is what it interrupts with: before the
  /// interrupt is acked, and the events drained.
  public func clearCause() { if interrupt?.msix != true { _ = isr.read(0, width: 1) } }

  /// The events the device has written, their buffers its own again.
  public func drain() -> [InputEvent] {
    guard let queue else { return [] }
    var out: [InputEvent] = []
    var slots: [Int] = []
    for done in queue.completed() {
      let slot = Int((done.address &- eventsBus) / 8)
      guard slot >= 0, slot < size else { continue }
      slots.append(slot)
      guard done.written >= 8 else { continue }
      let at = unsafe UnsafeRawPointer(bitPattern: events + UInt(8 * slot))!
      out.append(InputEvent(type: UInt16(littleEndian: unsafe at.loadUnaligned(as: UInt16.self)),
                            code: UInt16(littleEndian: unsafe at.loadUnaligned(fromByteOffset: 2, as: UInt16.self)),
                            value: Int32(littleEndian: unsafe at.loadUnaligned(fromByteOffset: 4, as: Int32.self))))
    }
    for slot in slots { _ = post(queue, slot) }
    if !slots.isEmpty { pci.notify(queue: 0, offset: offset) }
    return out
  }
}
