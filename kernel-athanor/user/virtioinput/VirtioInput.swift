// [BM] A virtio input device (Virtual I/O Device 1.2 §5.8) over PCI: a keyboard, a mouse or a tablet. The device writes 8-byte events (Linux's
// type, code and value) into buffers the driver keeps posted on queue 0; the driver reads them as the device's interrupt comes in.
import PCI
import Sys
import Virtio

public struct InputEvent: Equatable {
    public var type: UInt16, code: UInt16, value: Int32
    public static let key: UInt16 = 1, rel: UInt16 = 2, abs: UInt16 = 3, sync: UInt16 = 0
}

public final class VirtioInput {
    public let name: String
    public let eventTypes: [UInt8]
    public let xRange: ClosedRange<Int32>?, yRange: ClosedRange<Int32>?     // an absolute device's axes (ABS_X 0, ABS_Y 1)
    public private(set) var received = 0, interrupts = 0

    let device: Device<BARWindow>
    let notify: BARWindow, isr: BARWindow
    let notifyAt: Int
    let queue: SplitQueue
    let stream: Handle, memory: Handle
    public let interrupt: UInt64                                       // the controller input its INTx raises
    /// Its own message line (MSI-X), if it has one; else it raises INTx, `interrupt`.
    let held: LineHolder?
    let base: UInt64
    var bus: [UInt64] = []
    let slots: Int

    public static func isInput(_ f: PCIFunction) -> Bool { f.vendor == 0x1af4 && (f.device == 0x1052 || f.device == 0x1012) }

    public init(bus pci: PCIBus, function f: PCIFunction) throws(Status) {
        let caps = Capability.find(at: pci.capabilities(f), read8: { UInt8(truncatingIfNeeded: f.read($0, width: 1)) })
        var mapped: [Int: UInt64] = [:]
        func window(_ kind: Capability.Kind) throws(Status) -> BARWindow {
            guard let c = caps.first(where: { $0.kind == kind }) else { throw .unsupported }
            if mapped[c.bar] == nil { mapped[c.bar] = try pci.mapBAR(f, c.bar) }
            return BARWindow(base: mapped[c.bar]! + UInt64(c.offset))
        }
        let common = try window(.common), deviceConfig = try window(.device)
        notify = try window(.notify); isr = try window(.isr)
        let multiplier = UInt64(caps.first(where: { $0.kind == .notify })?.multiplier ?? 0)
        device = Device(common: common, device: deviceConfig)
        do throws(VirtioError) { _ = try device.negotiate(0) } catch { throw .unsupported }
        let id = Input.identity(device)
        name = id.name; eventTypes = id.eventTypes
        xRange = Input.absRange(device, axis: 0); yRange = Input.absRange(device, axis: 1)
        // the ring page, then one page of 8-byte event buffers
        var size = min(device.queueSize(0), 64)
        while size & (size - 1) != 0 { size &= size - 1 }
        guard size >= 4 else { throw .unsupported }
        slots = size
        let layout = QueueLayout(size: size)
        guard layout.bytes <= 4096 else { throw .unsupported }
        stream = try pci.stream(f)
        memory = try Memory.create(pages: 3, eager: true)
        base = try Memory.map(memory, length: 3 * 4096, Prot.read | Prot.write)
        guard let out = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(base + 2 * 4096)) else { throw .invalid }
        _ = try Stream.attach(stream, memory, length: 2 * 4096, addresses: out)
        bus = [load64(base + 2 * 4096), load64(base + 2 * 4096 + 8)]
        queue = unsafe SplitQueue(layout: layout, unsafe: UnsafeMutableRawPointer(bitPattern: UInt(base))!, busAddress: bus[0])
        interrupt = pci.interrupt(f).number
        // MSI-X where the device has it: a line of its own (no sharing), queue 0 on vector 0; else INTx.
        if let made = try pci.messageLine(f) {
            held = LineHolder(made.line, core: made.vectors[0].core)
            device.setConfigVector(Device<BARWindow>.noVector)
        } else {
            held = nil
            f.write(4, width: 2, f.read(4, width: 2) & ~0x400)                               // INTx on
        }
        let at: Int
        do throws(VirtioError) {
            at = try device.enable(queue: 0, size: size, descriptors: queue.descriptorsAddress, driver: queue.availableAddress, device: queue.usedAddress,
                                   vector: held != nil ? 0 : Device<BARWindow>.noVector)
        } catch { throw .unsupported }
        notifyAt = at * Int(multiplier)
        device.set(status: device.status | DeviceStatus.driverOK)
        queue.interrupts(true)
        for k in 0..<size { post(k) }
        if queue.needsNotify { notify.write(notifyAt, width: 2, 0) }
    }

    func post(_ slot: Int) {
        _ = queue.submit([Buffer(address: bus[1] + UInt64(slot * 8), length: 8, deviceWrites: true)])
    }

    /// The events the device has written, taken now (no waiting); the buffers go back to it.
    public func drain() -> [InputEvent] {
        var out: [InputEvent] = []
        for done in queue.completed() {
            let slot = Int((done.address - bus[1]) / 8)
            guard slot >= 0, slot < slots, done.written >= 8 else { post(max(0, min(slots - 1, slot))); continue }
            let at = base + 4096 + UInt64(slot * 8)
            let type = UInt16(load8(at)) | UInt16(load8(at + 1)) << 8, code = UInt16(load8(at + 2)) | UInt16(load8(at + 3)) << 8
            let v = UInt32(load8(at + 4)) | UInt32(load8(at + 5)) << 8 | UInt32(load8(at + 6)) << 16 | UInt32(load8(at + 7)) << 24
            out.append(InputEvent(type: type, code: code, value: Int32(bitPattern: v)))
            post(slot)
        }
        if !out.isEmpty, queue.needsNotify { notify.write(notifyAt, width: 2, 0) }
        received += out.count
        return out
    }

    /// Reads the device's interrupt cause (which lowers its line).
    func acknowledge() { _ = isr.read(0, width: 1); interrupts += 1 }
}

final class LineHolder { let line: Handle; let core: UInt64; init(_ l: consuming Handle, core: UInt64) { line = l; self.core = core } }

/// Every input device on the bus, each on its own MSI-X line where it has one, else one Line for each distinct interrupt they raise (two functions
/// may share one: a Line is taken once); one Wait_Set over them.
public final class InputHub {
    public private(set) var devices: [VirtioInput] = []
    final class Held { let number: UInt64; let holder: LineHolder
        init(_ n: UInt64, _ h: LineHolder) { number = n; holder = h }
        func ack() throws(Status) { try Line.ack(holder.line) }
    }
    var lines: [Held] = []
    /// Devices on message lines (MSI-X).
    public private(set) var messaged = 0
    let set: Handle
    /// Some function's interrupt is held by another program (one Line to an interrupt, and PCI INTx lines are shared on amd64): the hub then looks at the devices every 2 ms as well.
    public private(set) var polled = false

    public init(bus pci: PCIBus) throws(Status) {
        set = try WaitSet.create()
        for f in pci.functions where VirtioInput.isInput(f) {
            let d = try VirtioInput(bus: pci, function: f)
            if let m = d.held {
                try WaitSet.watch(set, m.line, mask: 1, cookie: UInt64(lines.count + 1))
                lines.append(Held(~0, m))
                messaged += 1
            } else if !lines.contains(where: { $0.number == d.interrupt }) {
                do throws(Status) {
                    let line = try pci.line(f)
                    try WaitSet.watch(set, line, mask: 1, cookie: UInt64(lines.count + 1))
                    lines.append(Held(d.interrupt, LineHolder(line, core: 0)))
                } catch {
                    guard error == .busy else { throw error }
                    polled = true
                }
            }
            devices.append(d)
        }
    }

    /// Message lines that have taken an interrupt, and whether each was taken on the core the kernel steered it to.
    public func steering() -> (taken: Int, asSteered: Bool) {
        var taken = 0, ok = true
        for h in lines where h.number == ~0 {
            guard let i = try? Line.info(h.holder.line), i.count > 0, let d = try? Line.detail(h.holder.line) else { continue }
            taken += 1
            if d.core != h.holder.core { ok = false }
        }
        return (taken, ok)
    }

    /// Waits for an interrupt, then takes every event every device has written: the device's index and the event.
    public func next() throws(Status) -> [(device: Int, event: InputEvent)] {
        var events = Events()
        if polled {
            do throws(Status) { try WaitSet.wait(set, into: &events, deadline: UInt64(Clock.monotonic() + 2_000_000)) } catch { guard error == .timedOut else { throw error } }
        } else {
            try WaitSet.wait(set, into: &events)
        }
        for d in devices { d.acknowledge() }
        for i in 0..<events.count { try lines[Int(events.cookie(i)) - 1].ack() }
        var out: [(device: Int, event: InputEvent)] = []
        for (i, d) in devices.enumerated() { for e in d.drain() { out.append((i, e)) } }
        return out
    }
}
