// [BM] A virtio block device (Virtual I/O Device 1.2 §5.2) over PCI, driven from one thread: a request is submitted and waited for on the device's
// Line. The rings, the request header and its status, and 128 KiB of data pages are one Memory the device reaches through a Stream.
import PCI
import Sys
import Virtio

public final class VirtioBlk {
    public static let sectorSize: UInt64 = 512
    public static let dataPages: UInt64 = 32
    public let sectors: UInt64
    public let readOnly: Bool
    public private(set) var requests = 0, interrupts = 0

    let device: Device<BARWindow>
    let notify: BARWindow
    let isr: BARWindow
    let notifyAt: Int
    let queue: SplitQueue
    var wake: LineWake? = nil
    /// The device interrupts by MSI-X (its own line), not INTx.
    public private(set) var message = false
    /// The core the kernel steered its MSI-X vector to.
    public private(set) var steeredCore: UInt64 = 0
    /// The core that took the last interrupt (nil before the first, or with no line yet).
    public var lastCore: UInt64? {
        guard let w = wake, let d = try? Line.detail(w.line), (try? Line.info(w.line).count) ?? 0 > 0 else { return nil }
        return d.core
    }
    let stream: Handle, memory: Handle, pciBus: PCIBus, function: PCIFunction
    let base: UInt64                                           // the Memory mapped here
    var bus: [UInt64] = []                                     // each page's device address

    /// A line and its wait set, one for every device on an interrupt: devices that share a pin share the handle, so a caller must have one
    /// request on the devices at a time (blkd's lock).
    nonisolated(unsafe) static var wakes: [(number: Int, wake: LineWake)] = []
    static func wake(_ bus: PCIBus, _ f: PCIFunction) throws(Status) -> LineWake {
        let n = Int(bus.interrupt(f).number)
        for w in wakes where w.number == n { return w.wake }
        let set = try WaitSet.create()
        let line = try bus.line(f)
        try WaitSet.watch(set, line, mask: 1, cookie: 1)
        let made = LineWake(set: set, line: line)
        wakes.append((n, made))
        return made
    }

    public static func isBlock(_ f: PCIFunction) -> Bool { f.vendor == 0x1af4 && (f.device == 0x1042 || f.device == 0x1001) }

    public init(bus pci: PCIBus, function f: PCIFunction) throws(Status) {
        // the capabilities say which BAR holds the common, notify, ISR and device configurations
        let caps = Capability.find(at: pci.capabilities(f), read8: { f.read($0, width: 1).asByte })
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
        do throws(VirtioError) { _ = try device.negotiate(1 << 5 | 1 << 6 | 1 << 9) } catch { throw .unsupported }
        readOnly = device.features & (1 << 5) != 0
        sectors = device.config(0, width: 8)
        // memory the device reaches
        stream = try pci.stream(f)
        memory = try Memory.create(pages: Self.dataPages + 3, eager: true)
        base = try Memory.map(memory, length: (Self.dataPages + 3) * 4096, Prot.read | Prot.write)
        let list = base + (Self.dataPages + 2) * 4096
        guard let out = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(list)) else { throw .invalid }
        _ = try Stream.attach(stream, memory, length: (Self.dataPages + 2) * 4096, addresses: out)
        var i: UInt64 = 0
        while i < Self.dataPages + 2 { bus.append(load64(list + i * 8)); i += 1 }
        // the queue (one page of rings) and the interrupt
        var size = min(device.queueSize(0), 128)
        while size & (size - 1) != 0 { size &= size - 1 }
        guard size >= 4 else { throw .unsupported }
        let layout = QueueLayout(size: size)
        guard layout.bytes <= 4096 else { throw .unsupported }
        queue = unsafe SplitQueue(layout: layout, unsafe: UnsafeMutableRawPointer(bitPattern: UInt(base))!, busAddress: bus[0])
        pciBus = pci
        function = f
        // MSI-X where the device has it: a line of its own, queue 0 on vector 0 and no configuration interrupt; else INTx, taken at the first request.
        if let made = try pci.messageLine(f) {
            let set = try WaitSet.create()
            try WaitSet.watch(set, made.line, mask: 1, cookie: 1)
            wake = LineWake(set: set, line: made.line)
            steeredCore = made.vectors[0].core
            message = true
            device.setConfigVector(Device<BARWindow>.noVector)
        }
        let at: Int
        do throws(VirtioError) {
            at = try device.enable(queue: 0, size: size, descriptors: queue.descriptorsAddress, driver: queue.availableAddress, device: queue.usedAddress,
                                   vector: message ? 0 : Device<BARWindow>.noVector)
        } catch { throw .unsupported }
        notifyAt = at * Int(multiplier)
        device.set(status: device.status | DeviceStatus.driverOK)
    }

    /// One request: `type` (0 read, 1 write, 4 flush), `sector`, and `bytes` of the data pages (a whole number of sectors).
    func request(_ type: UInt32, sector: UInt64, bytes: Int) throws(Status) {
        let header = base + 4096
        for k in 0..<4 { store8(header + UInt64(k), UInt64(type >> (8 * UInt32(k))) & 0xff) }
        for k in 4..<8 { store8(header + UInt64(k), 0) }
        for k in 0..<8 { store8(header + 8 + UInt64(k), (sector >> (8 * UInt64(k))) & 0xff) }
        store8(header + 16, 0xff)
        var buffers = [Buffer(address: bus[1], length: 16, deviceWrites: false)]
        var left = bytes, page = 2
        while left > 0 {
            let n = min(left, 4096)
            buffers.append(Buffer(address: bus[page], length: UInt32(n), deviceWrites: type == 0))
            left -= n; page += 1
        }
        buffers.append(Buffer(address: bus[1] + 16, length: 1, deviceWrites: true))
        // The interrupt is taken at the first request, so a device that is never used holds no line.
        if wake == nil { wake = try Self.wake(pciBus, function) }
        guard queue.submit(buffers) != nil else { throw .busy }
        queue.interrupts(true)
        if queue.needsNotify { notify.write(notifyAt, width: 2, 0) }
        var done = false
        while !done {
            var events = Events()
            try WaitSet.wait(wake!.set, into: &events)
            interrupts += 1
            if !message { _ = isr.read(0, width: 1) }                                       // the device's cause, read: the line goes down
            try Line.ack(wake!.line)                                                        // (a message is not held: taken back before the queue is read)
            done = !queue.completed().isEmpty
        }
        requests += 1
        guard load8(header + 16) == 0 else { throw .invalid }
    }

    /// Reads `count` sectors (at most 256) from `sector` into `buffer`.
    public func read(sector: UInt64, count: Int, into buffer: UnsafeMutableRawPointer) throws(Status) {
        guard count > 0, count * 512 <= Int(Self.dataPages) * 4096, sector + UInt64(count) <= sectors else { throw .invalid }
        try request(0, sector: sector, bytes: count * 512)
        unsafe buffer.copyMemory(from: UnsafeRawPointer(bitPattern: UInt(base + 2 * 4096))!, byteCount: count * 512)
    }

    public func write(sector: UInt64, count: Int, from buffer: UnsafeRawPointer) throws(Status) {
        guard count > 0, count * 512 <= Int(Self.dataPages) * 4096, sector + UInt64(count) <= sectors, !readOnly else { throw .invalid }
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(base + 2 * 4096))!.copyMemory(from: buffer, byteCount: count * 512)
        try request(1, sector: sector, bytes: count * 512)
    }

    public func flush() throws(Status) { try request(4, sector: 0, bytes: 0) }
}

extension UInt64 { var asByte: UInt8 { UInt8(truncatingIfNeeded: self) } }

final class LineWake {
    let set: Handle, line: Handle
    init(set: consuming Handle, line: consuming Handle) { self.set = set; self.line = line }
}
