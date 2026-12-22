// SPDX-License-Identifier: BSD-3-Clause

// A virtio console (Virtual I/O Device 1.2 §5.3) without the multiport
// feature: port 0's two queues, receive (the device writes into buffers
// kept posted) and transmit. It is the byte link to the host that QEMU's
// `virtconsole` gives a chardev. Polled, by one thread: the queues are
// looked at when the caller wants bytes.

import DriverHost
import Sys
import Virtio

@safe public final class VirtioConsole {
  static let slots = 16, slotBytes = 256
  /// The most bytes one `send` takes.
  public static let most = 4096

  public private(set) var received = 0, sent = 0

  let pci: PCIDevice
  let memory: PinnedMemory
  let receiveQueue: SplitQueue, transmitQueue: SplitQueue
  let receiveOffset: Int, transmitOffset: Int
  let slotCount: Int
  let slotsAddress: UInt, slotsBus: UInt64
  let outAddress: UInt, outBus: UInt64

  public init(_ resources: inout DeviceResources) throws(Status) {
    guard let bti = resources.takeBTI() else { throw Status.notFound }
    pci = try PCIDevice(resources)
    guard pci.notify != nil else { throw Status.notSupported }
    let config = try resources.mapConfig()
    config.store16(4, config.load16(4) | 0x400)  // polled: INTx off
    let device = pci.device
    do throws(VirtioError) { _ = try device.negotiate(0) } catch { throw Status.notSupported }
    memory = PinnedMemory(bti: bti)
    slotCount = device.queueSize(most: Self.slots, [0, 1])
    guard slotCount >= 4 else { throw Status.notSupported }
    (receiveQueue, receiveOffset) = try device.makeQueue(0, size: slotCount, memory: memory)
    (transmitQueue, transmitOffset) = try device.makeQueue(1, size: slotCount, memory: memory)
    let slots = try unsafe memory.allocate(bytes: slotCount * Self.slotBytes)
    let out = try unsafe memory.allocate(bytes: Self.most)
    (slotsAddress, slotsBus) = unsafe (UInt(bitPattern: slots.pointer), slots.bus)
    (outAddress, outBus) = unsafe (UInt(bitPattern: out.pointer), out.bus)
    device.set(status: device.status | DeviceStatus.driverOK)
    receiveQueue.interrupts(false)
    transmitQueue.interrupts(false)
    for i in 0..<slotCount { post(i) }
    pci.notify(queue: 0, offset: receiveOffset)
  }

  func post(_ slot: Int) {
    _ = receiveQueue.submit([Buffer(address: slotsBus + UInt64(slot * Self.slotBytes), length: UInt32(Self.slotBytes),
                                    deviceWrites: true)])
  }

  /// The bytes the host has sent, taken now; their buffers are the
  /// device's again.
  public func receive() -> [UInt8] {
    var out: [UInt8] = []
    var any = false
    for done in receiveQueue.completed() {
      let slot = Int((done.address &- slotsBus) / UInt64(Self.slotBytes))
      guard slot >= 0, slot < slotCount else { continue }
      let at = unsafe UnsafeRawPointer(bitPattern: slotsAddress + UInt(slot * Self.slotBytes))!
      unsafe out.append(contentsOf: UnsafeRawBufferPointer(start: at, count: min(Int(done.written), Self.slotBytes)))
      post(slot)
      any = true
    }
    if any { pci.notify(queue: 0, offset: receiveOffset) }
    received += out.count
    return out
  }

  /// Sends `bytes` (`most` at once) and waits until the device has taken
  /// them. Nothing reaches the host before it has connected.
  public func send(_ bytes: [UInt8]) throws(Status) {
    guard !bytes.isEmpty else { return }
    guard bytes.count <= Self.most else { throw Status.outOfRange }
    unsafe bytes.withUnsafeBytes {
      unsafe UnsafeMutableRawPointer(bitPattern: outAddress)!.copyMemory(from: $0.baseAddress!, byteCount: bytes.count)
    }
    guard transmitQueue.submit([Buffer(address: outBus, length: UInt32(bytes.count), deviceWrites: false)]) != nil else {
      throw Status.noResources
    }
    pci.notify(queue: 1, offset: transmitOffset)
    while transmitQueue.completed().isEmpty { sleep(until: Clock.monotonic() + 1_000_000) }
    sent += bytes.count
  }
}
