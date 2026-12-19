// [BM] A virtio console (Virtual I/O Device 1.2 §5.3) over PCI, without the multiport feature: port 0's two queues, receive (the device writes into
// buffers the driver keeps posted) and transmit. It is the byte link to the host that QEMU's `virtconsole` gives a chardev. Polled: the driver's
// callers look at the queues when they want bytes.
import PCI
import Sys
import Virtio

public final class VirtioConsole {
    public static let slotBytes: UInt64 = 256
    public private(set) var received = 0, sent = 0

    let device: Device<BARWindow>
    let notify: BARWindow
    let rx: SplitQueue, tx: SplitQueue
    let rxNotify: Int, txNotify: Int
    let stream: Handle, memory: Handle
    let base: UInt64
    var bus: [UInt64] = []
    let slots: Int

    public static func isConsole(_ f: PCIFunction) -> Bool { f.vendor == 0x1af4 && (f.device == 0x1043 || f.device == 0x1003) }

    public init(bus pci: PCIBus, function f: PCIFunction) throws(Status) {
        let caps = Capability.find(at: pci.capabilities(f), read8: { UInt8(truncatingIfNeeded: f.read($0, width: 1)) })
        var mapped: [Int: UInt64] = [:]
        func window(_ kind: Capability.Kind) throws(Status) -> BARWindow {
            guard let c = caps.first(where: { $0.kind == kind }) else { throw .unsupported }
            if mapped[c.bar] == nil { mapped[c.bar] = try pci.mapBAR(f, c.bar) }
            return BARWindow(base: mapped[c.bar]! + UInt64(c.offset))
        }
        let common = try window(.common), deviceConfig = try window(.device)
        notify = try window(.notify)
        let multiplier = UInt64(caps.first(where: { $0.kind == .notify })?.multiplier ?? 0)
        device = Device(common: common, device: deviceConfig)
        do throws(VirtioError) { _ = try device.negotiate(0) } catch { throw .unsupported }
        // pages: 0 the receive ring, 1 the transmit ring, 2 the receive buffers (16 of 256 bytes), 3 the transmit buffer, 4 the address list
        var size = min(device.queueSize(0), 16)
        while size & (size - 1) != 0 { size &= size - 1 }
        guard size >= 4, min(device.queueSize(1), 16) >= 4 else { throw .unsupported }
        slots = size
        let layout = QueueLayout(size: size)
        guard layout.bytes <= 4096 else { throw .unsupported }
        stream = try pci.stream(f)
        memory = try Memory.create(pages: 5, eager: true)
        base = try Memory.map(memory, length: 5 * 4096, Prot.read | Prot.write)
        guard let out = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(base + 4 * 4096)) else { throw .invalid }
        _ = try Stream.attach(stream, memory, length: 4 * 4096, addresses: out)
        var i: UInt64 = 0
        while i < 4 { bus.append(load64(base + 4 * 4096 + i * 8)); i += 1 }
        rx = unsafe SplitQueue(layout: layout, unsafe: UnsafeMutableRawPointer(bitPattern: UInt(base))!, busAddress: bus[0])
        tx = unsafe SplitQueue(layout: layout, unsafe: UnsafeMutableRawPointer(bitPattern: UInt(base + 4096))!, busAddress: bus[1])
        f.write(4, width: 2, f.read(4, width: 2) | 0x400)                                     // no interrupts: polled
        do throws(VirtioError) {
            rxNotify = try device.enable(queue: 0, size: size, descriptors: rx.descriptorsAddress, driver: rx.availableAddress, device: rx.usedAddress) * Int(multiplier)
            txNotify = try device.enable(queue: 1, size: size, descriptors: tx.descriptorsAddress, driver: tx.availableAddress, device: tx.usedAddress) * Int(multiplier)
        } catch { throw .unsupported }
        device.set(status: device.status | DeviceStatus.driverOK)
        rx.interrupts(false); tx.interrupts(false)
        for k in 0..<size { post(k) }
        notify.write(rxNotify, width: 2, 0)
    }

    func post(_ slot: Int) {
        _ = rx.submit([Buffer(address: bus[2] + UInt64(slot) * Self.slotBytes, length: UInt32(Self.slotBytes), deviceWrites: true)])
    }

    /// The bytes the host has sent, taken now (no waiting); the buffers go back to the device.
    public func receive() -> [UInt8] {
        var out: [UInt8] = []
        for done in rx.completed() {
            let slot = Int((done.address - bus[2]) / Self.slotBytes)
            guard slot >= 0, slot < slots else { continue }
            let at = base + 2 * 4096 + UInt64(slot) * Self.slotBytes
            var k: UInt64 = 0
            while k < UInt64(done.written) && k < Self.slotBytes { out.append(UInt8(truncatingIfNeeded: load8(at + k))); k += 1 }
            post(slot)
        }
        notify.write(rxNotify, width: 2, 0)
        received += out.count
        return out
    }

    /// Sends `bytes` (up to 4096 at once) and waits until the device has taken them. Nothing reaches the host before it has connected.
    public func send(_ bytes: [UInt8]) throws(Status) {
        guard bytes.count <= 4096 else { throw .invalid }
        var k = 0
        while k < bytes.count { store8(base + 3 * 4096 + UInt64(k), UInt64(bytes[k])); k += 1 }
        guard tx.submit([Buffer(address: bus[3], length: UInt32(bytes.count), deviceWrites: false)]) != nil else { throw .busy }
        notify.write(txNotify, width: 2, 0)
        while tx.completed().isEmpty { sleep(until: Clock.monotonic() + 1_000_000) }
        sent += bytes.count
    }
}
