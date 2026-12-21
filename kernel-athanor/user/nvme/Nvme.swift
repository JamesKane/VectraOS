// [BM] An NVM Express controller (NVM Express Base 1.4) over PCI, driven from one thread, as drivers/block/nvme's Controller.swift takes one
// from firmware: turned off (CC.EN, CSTS.RDY waited for), given an admin queue pair and turned on with 4 KiB pages and the NVM command set,
// identified with its first active namespace, and given one I/O queue pair. Admin commands are polled; an I/O command is waited for on the
// controller's MSI-X vector 0 (a message Line), or polled where the kernel makes it no message line. Every wait is bounded. The queues, the
// Identify page, a PRP list page and 128 KiB of data pages are one Memory the controller reaches through a Stream (Normal memory, as the
// kernel maps all memory: never Device memory for what a device reads and writes).
//
// Writes, and every admin command but the ones that read or make queues, are refused unless the controller is QEMU's (vendor 1b36) and the
// namespace's serial is `athanor-scratch`, the test's scratch disk: a board's disks hold other systems and are only ever read here.
import PCI
import Sys

public final class Nvme {
    public static let pageSize: UInt64 = 4096
    public static let dataPages: UInt64 = 32
    /// The serial number of the one controller writes may go to (with QEMU's vendor id).
    public static let scratchSerial = "athanor-scratch"

    enum Reg {
        static let cap = 0x00, version = 0x08, cc = 0x14, csts = 0x1c, aqa = 0x24, asq = 0x28, acq = 0x30
    }
    enum Opcode {
        static let flush: UInt64 = 0x00, write: UInt64 = 0x01, read: UInt64 = 0x02
        static let createSQ: UInt64 = 0x01, createCQ: UInt64 = 0x05, identify: UInt64 = 0x06, setFeatures: UInt64 = 0x09
    }
    /// The admin commands sent to a controller that is not the scratch disk's: Identify, and the I/O queues' making. Nothing that changes
    /// data or what the controller keeps.
    static let readOnlyAdmin: [UInt64] = [Opcode.identify, Opcode.createCQ, Opcode.createSQ]

    public static func isNvme(_ f: PCIFunction) -> Bool { f.classCode == 0x01_08_02 }

    public private(set) var model = "", serial = "", firmware = ""
    public let vendor: UInt16
    public let version: UInt32
    public private(set) var namespace: UInt32 = 0
    public private(set) var sectors: UInt64 = 0
    public private(set) var sectorSize = 512
    /// The most sectors one request moves: the data pages, or less where the controller's MDTS says so.
    public private(set) var maxSectors = 0
    public private(set) var writeCache = false
    /// Writes are refused: every controller but QEMU's scratch disk (and every one until Identify has said which it is).
    public private(set) var readOnly = true
    /// The controller's Identify said the vendor id its PCI configuration does: its first DMA write reached memory (and its command fetch read it).
    public private(set) var identifyMatched = false
    public private(set) var requests = 0, interrupts = 0, polls = 0
    /// I/O completions found by polling after a wait for the interrupt ran out (a vector that never came).
    public private(set) var missed = 0
    /// The I/O queue interrupts by MSI-X (else it is polled).
    public private(set) var message = false
    public private(set) var steeredCore: UInt64 = 0
    /// Why the kernel made no message line, if it refused one (nil: it made one, or the function has neither MSI nor MSI-X).
    public private(set) var messageRefused: Status? = nil

    let pci: PCIBus, function: PCIFunction
    let regs: UInt64
    let stride: UInt64
    let timeout: Int64
    let memory: Handle, stream: Handle
    let base: UInt64
    var bus: [UInt64] = []
    var wait: NvmeWake? = nil
    let entries: UInt64, ioEntries: UInt64
    var adminTail: UInt64 = 0, adminHead: UInt64 = 0, adminPhase: UInt64 = 1
    var ioTail: UInt64 = 0, ioHead: UInt64 = 0, ioPhase: UInt64 = 1
    var commandId: UInt64 = 0

    // The Memory's pages: 0 admin submissions, 1 admin completions, 2 I/O submissions, 3 I/O completions, 4 Identify, 5 a PRP list, 6... data.
    static let pages: UInt64 = 6 + dataPages
    func page(_ i: UInt64) -> UInt64 { base + i * Self.pageSize }

    func read32(_ o: Int) -> UInt64 { mmioRead(regs + UInt64(o), width: 4) }
    func write32(_ o: Int, _ v: UInt64) { mmioWrite(regs + UInt64(o), width: 4, v & 0xffff_ffff) }
    func write64(_ o: Int, _ v: UInt64) { write32(o, v); write32(o + 4, v >> 32) }

    /// Takes the controller at `f`: BAR 0 mapped, bus mastering on and relaxed ordering off (as FreeBSD has it on the CIX Sky1), then set up
    /// as the header says. A setup that fails turns the controller off again.
    public init(bus pci: PCIBus, function f: PCIFunction) throws(Status) {
        self.pci = pci
        function = f
        vendor = f.vendor
        regs = try pci.mapBAR(f, 0)
        // PCI Express Device Control: relaxed ordering (bit 4) off.
        for at in pci.capabilities(f) where f.read(at, width: 1) == 0x10 {
            f.write(at + 8, width: 2, f.read(at + 8, width: 2) & ~0x10)
        }
        let cap = mmioRead(regs, width: 4) | mmioRead(regs + 4, width: 4) << 32
        version = UInt32(truncatingIfNeeded: mmioRead(regs + UInt64(Reg.version), width: 4))
        guard cap >> 37 & 1 != 0, cap >> 48 & 0xf == 0 else { throw .unsupported }      // the NVM command set; 4 KiB pages allowed
        entries = min(64, (cap & 0xffff) + 1)
        ioEntries = entries
        guard entries >= 2 else { throw .unsupported }
        stride = 4 << (cap >> 32 & 0xf)
        timeout = Int64(cap >> 24 & 0xff) * 500_000_000 + 500_000_000
        memory = try Memory.create(pages: Self.pages + 1, eager: true)
        base = try Memory.map(memory, length: (Self.pages + 1) * Self.pageSize, Prot.read | Prot.write)
        stream = try pci.stream(f)
        let list = base + Self.pages * Self.pageSize
        guard let out = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(list)) else { throw .invalid }
        _ = try Stream.attach(stream, memory, length: Self.pages * Self.pageSize, addresses: out)
        var i: UInt64 = 0
        while i < Self.pages { bus.append(load64(list + i * 8)); i += 1 }

        // Off first: firmware's driver may have left it on.
        guard Self.disable(regs: regs, timeout: timeout) else { throw .timedOut }
        write32(Reg.aqa, (entries - 1) << 16 | (entries - 1))
        write64(Reg.asq, bus[0])
        write64(Reg.acq, bus[1])
        write32(Reg.cc, 4 << 20 | 6 << 16 | 1)                                              // 16-byte completions, 64-byte commands, on
        guard Self.until(timeout, { self.read32(Reg.csts) & 3 != 0 }), read32(Reg.csts) & 2 == 0 else {
            _ = Self.disable(regs: regs, timeout: timeout); throw .invalid
        }
        do throws(Status) { try setUp() } catch { _ = Self.disable(regs: regs, timeout: timeout); throw error }
    }

    /// Identify, the namespace, the interrupt and the I/O queue pair, on a controller just turned on.
    func setUp() throws(Status) {
        // Identify Controller, into a page the controller has not written yet: its vendor id read back says its DMA reached memory.
        var k: UInt64 = 0
        while k < Self.pageSize { store8(page(4) + k, 0xa5); k += 1 }
        try adminCommand(Opcode.identify, nsid: 0, prp: bus[4], cdw10: 1)
        identifyMatched = load8(page(4)) | load8(page(4) + 1) << 8 == UInt64(function.vendor)
        serial = Self.text(page(4) + 4, 20); model = Self.text(page(4) + 24, 40); firmware = Self.text(page(4) + 64, 8)
        let mdts = load8(page(4) + 77)
        writeCache = load8(page(4) + 525) & 1 != 0
        readOnly = !(function.vendor == 0x1b36 && Self.same(serial, Self.scratchSerial))
        var most = Self.dataPages
        if mdts > 0, mdts < 6, 1 << mdts < most { most = 1 << mdts }

        // The first active namespace (CNS 2), then its size and format (CNS 0).
        try adminCommand(Opcode.identify, nsid: 0, prp: bus[4], cdw10: 2)
        let ns = UInt32(truncatingIfNeeded: load32(page(4)))
        guard ns != 0 else { throw .invalid }
        try adminCommand(Opcode.identify, nsid: UInt64(ns), prp: bus[4], cdw10: 0)
        let size = load64(page(4))
        let format = load8(page(4) + 26) & 0xf
        let lbads = load8(page(4) + 128 + 4 * format + 2)
        guard lbads >= 9, lbads <= 12 else { throw .unsupported }
        namespace = ns; sectors = size; sectorSize = 1 << Int(lbads)
        maxSectors = Int(most * Self.pageSize) / sectorSize
        // MSI-X vector 0 for the I/O completions where the kernel makes a message line; else the queue is polled.
        do throws(Status) {
            if let m = try pci.messageLine(function) {
                let set = try WaitSet.create()
                try WaitSet.watch(set, m.line, mask: 1, cookie: 1)
                steeredCore = m.vectors[0].core
                wait = NvmeWake(set: set, line: m.line)
                message = true
            } else { messageRefused = pci.messageRefusal }
        } catch { messageRefused = error }
            // One I/O queue pair: completions (queue 1, physically contiguous, interrupts on vector 0 when there is a line), then submissions.
        if !readOnly { try adminCommand(Opcode.setFeatures, nsid: 0, prp: 0, cdw10: 0x07, cdw11: 0) }   // Number of Queues: one each
        try adminCommand(Opcode.createCQ, nsid: 0, prp: bus[3], cdw10: (ioEntries - 1) << 16 | 1, cdw11: (message ? 2 : 0) | 1)
        try adminCommand(Opcode.createSQ, nsid: 0, prp: bus[2], cdw10: (ioEntries - 1) << 16 | 1, cdw11: 1 << 16 | 1)
        // The admin queue's completions raise vector 0 too (it always interrupts): what they raised is taken back before the first I/O.
        if let w = wait { try Line.ack(w.line) }
    }

    /// Text of an Identify field: its bytes, trailing spaces and NULs dropped.
    static func text(_ at: UInt64, _ n: UInt64) -> String {
        var bytes: [UInt8] = []
        var i: UInt64 = 0
        while i < n { bytes.append(UInt8(truncatingIfNeeded: load8(at + i))); i += 1 }
        while let last = bytes.last, last == 0x20 || last == 0 { bytes.removeLast() }
        for i in bytes.indices where bytes[i] < 0x20 || bytes[i] > 0x7e { bytes[i] = 0x3f }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var i = 0
        while i < x.count { if x[i] != y[i] { return false }; i += 1 }
        return true
    }

    /// Whether `done` came true within `nanoseconds`.
    static func until(_ nanoseconds: Int64, _ done: () -> Bool) -> Bool {
        let end = Clock.monotonic() + nanoseconds
        while !done() { if Clock.monotonic() >= end { return done() } }
        return true
    }

    /// The controller turned off (CC.EN cleared, CSTS.RDY waited for): it reads and writes no memory after. False if it never said so.
    static func disable(regs: UInt64, timeout: Int64) -> Bool {
        let cc = mmioRead(regs + UInt64(Reg.cc), width: 4)
        if cc & 1 != 0 { mmioWrite(regs + UInt64(Reg.cc), width: 4, cc & ~1) }
        return until(timeout) { mmioRead(regs + UInt64(Reg.csts), width: 4) & 1 == 0 }
    }

    /// A normal shutdown (CC.SHN, CSTS.SHST waited for), then off: the controller is left as a reset leaves it, with nothing of ours.
    public func shutdown() {
        write32(Reg.cc, read32(Reg.cc) & ~(3 << 14) | 1 << 14)
        _ = Self.until(timeout) { self.read32(Reg.csts) >> 2 & 3 == 2 }
        _ = Self.disable(regs: regs, timeout: timeout)
        if wait != nil { _ = try? pci.maskVector(function, bit: 0, masked: true) }
        function.write(4, width: 2, function.read(4, width: 2) & ~4)                           // bus mastering off: it reaches no memory of ours
    }

    /// A 64-byte command at `tail` of the queue at `queuePage`.
    func command(_ queuePage: UInt64, _ tail: UInt64, opcode: UInt64, nsid: UInt64, prp1: UInt64, prp2: UInt64, cdw10: UInt64, cdw11: UInt64,
                 cdw12: UInt64) -> UInt64 {
        commandId = (commandId + 1) & 0xffff
        let at = page(queuePage) + tail * 64
        var k: UInt64 = 0
        while k < 64 { store64(at + k, 0); k += 8 }
        store64(at, opcode | commandId << 16 | nsid << 32)
        store64(at + 24, prp1); store64(at + 32, prp2)
        store64(at + 40, cdw10 & 0xffff_ffff | (cdw11 & 0xffff_ffff) << 32)
        store64(at + 48, cdw12 & 0xffff_ffff)
        return commandId
    }

    /// The completion at `head` of the queue at `queuePage` if the controller has posted it (its phase is `phase`): its command id and status.
    func completion(_ queuePage: UInt64, _ head: UInt64, _ phase: UInt64) -> (id: UInt64, status: UInt64)? {
        let dw3 = load32(page(queuePage) + head * 16 + 12)
        guard dw3 >> 16 & 1 == phase else { return nil }
        ath_dma_barrier()                                                                    // the entry after the phase that says it is new
        let full = load32(page(queuePage) + head * 16 + 12)
        return (full & 0xffff, full >> 17 & 0x7fff)
    }

    /// An admin command, polled to its end (the controller's own timeout at most).
    func adminCommand(_ opcode: UInt64, nsid: UInt64, prp: UInt64, cdw10: UInt64, cdw11: UInt64 = 0) throws(Status) {
        guard !readOnly || Self.readOnlyAdmin.contains(opcode) else { throw .noRights }
        let id = command(0, adminTail, opcode: opcode, nsid: nsid, prp1: prp, prp2: 0, cdw10: cdw10, cdw11: cdw11, cdw12: 0)
        adminTail = (adminTail + 1) % entries
        ath_dma_barrier()                                                                    // the command before the doorbell that covers it
        write32(0x1000, adminTail)
        var got: (id: UInt64, status: UInt64)? = nil
        let answered = Self.until(timeout) { got = self.completion(1, self.adminHead, self.adminPhase); return got != nil }
        guard answered, let c = got else { throw .timedOut }
        adminHead += 1
        if adminHead == entries { adminHead = 0; adminPhase ^= 1 }
        write32(0x1000 + Int(stride), adminHead)
        guard c.id == id, c.status == 0 else { throw .invalid }
    }

    /// An I/O command (read, write or flush) of `count` sectors from `lba` through the data pages, waited for: on the interrupt, the queue
    /// read after each, or by polling; a wait for the interrupt that runs out polls once more before it fails.
    func io(_ opcode: UInt64, lba: UInt64, count: Int) throws(Status) {
        let bytes = UInt64(count * sectorSize)
        var prp1: UInt64 = 0, prp2: UInt64 = 0
        if bytes > 0 {
            let pagesUsed = (bytes + Self.pageSize - 1) / Self.pageSize
            prp1 = bus[6]
            if pagesUsed == 2 { prp2 = bus[7] } else if pagesUsed > 2 {
                var p: UInt64 = 1
                while p < pagesUsed { store64(page(5) + (p - 1) * 8, bus[Int(6 + p)]); p += 1 }
                prp2 = bus[5]
            }
        }
        let id = command(2, ioTail, opcode: opcode, nsid: UInt64(namespace), prp1: prp1, prp2: prp2, cdw10: lba & 0xffff_ffff, cdw11: lba >> 32,
                         cdw12: count > 0 ? UInt64(count - 1) : 0)
        ioTail = (ioTail + 1) % ioEntries
        ath_dma_barrier()
        write32(0x1000 + 2 * Int(stride), ioTail)
        var got: (id: UInt64, status: UInt64)? = nil
        let end = Clock.monotonic() + max(timeout, 5_000_000_000)
        while got == nil {
            if let w = wait {
                var events = Events()
                do throws(Status) { try WaitSet.wait(w.set, into: &events, deadline: UInt64(end)) } catch {
                    guard error == .timedOut else { throw error }
                }
                if events.count > 0 { interrupts += 1; try Line.ack(w.line) }                     // taken back before the queue is read
                got = completion(3, ioHead, ioPhase)
                if got == nil, events.count == 0 { got = completion(3, ioHead, ioPhase); if got != nil { missed += 1 } else { throw .timedOut } }
            } else {
                got = completion(3, ioHead, ioPhase)
                if got == nil { polls += 1; if Clock.monotonic() >= end { throw .timedOut } }
            }
        }
        ioHead += 1
        if ioHead == ioEntries { ioHead = 0; ioPhase ^= 1 }
        write32(0x1000 + 3 * Int(stride), ioHead)
        requests += 1
        guard let c = got, c.id == id, c.status == 0 else { throw .invalid }
    }

    /// Reads `count` sectors (at most `maxSectors`) from `sector` into `buffer`.
    public func read(sector: UInt64, count: Int, into buffer: UnsafeMutableRawPointer) throws(Status) {
        guard count > 0, count <= maxSectors, sector < sectors, UInt64(count) <= sectors - sector else { throw .invalid }
        try io(Opcode.read, lba: sector, count: count)
        unsafe buffer.copyMemory(from: UnsafeRawPointer(bitPattern: UInt(page(6)))!, byteCount: count * sectorSize)
    }

    /// Writes `count` sectors to `sector`: only the scratch disk's (`readOnly` otherwise, refused `noRights`).
    public func write(sector: UInt64, count: Int, from buffer: UnsafeRawPointer) throws(Status) {
        guard !readOnly else { throw .noRights }
        guard count > 0, count <= maxSectors, sector < sectors, UInt64(count) <= sectors - sector else { throw .invalid }
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(page(6)))!.copyMemory(from: buffer, byteCount: count * sectorSize)
        try io(Opcode.write, lba: sector, count: count)
    }

    /// The controller's Flush where it keeps a volatile write cache (only a writable disk can have anything in it).
    public func flush() throws(Status) {
        guard !readOnly, writeCache else { return }
        try io(Opcode.flush, lba: 0, count: 0)
    }

    /// `bb:d.f` and the controller's names, for a log line.
    public var place: String { function.place }
}

/// The I/O queue's message line and the wait set that watches it.
final class NvmeWake {
    let set: Handle, line: Handle
    init(set: consuming Handle, line: consuming Handle) { self.set = set; self.line = line }
}
