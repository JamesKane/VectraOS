// [BM] A Realtek RTL8126 on Athanor: Croi's rge(3) brings the chip up (Chip.swift, with Realtek's code for the RTL8126_2, compiled here as it
// is), over BAR 2 mapped through a window of the root lease, with small receive and transmit rings in one Memory the chip reaches through a
// Stream. One thread drives it, polled: no interrupt is taken (the chip's are masked). The descriptor formats are rge(3)'s (Rings.swift):
// 32 bytes each, OWN while the chip has it, EOR on the last.
//
// `loopback` sends a frame to the chip's own address and waits for it to come back without the LAN: the MAC's loopback first (TXCFG's
// loopback-test bits, as FreeBSD's re(4) sets them for its diagnostic, RL_LOOPTEST_ON_CPLUS), then the PHY's (the MII control register's
// loopback bit, IEEE 802.3 22.2.4.1.2), then back to normal and autonegotiation.
import DriverHost
import PCI
import Sys

public final class RgeNic {
    static let count = 16
    static let bufferSize: UInt64 = 2048
    static let pages: UInt64 = 2 + 8 + 1                       // receive ring, transmit ring, 16 receive buffers, one transmit buffer
    /// A frame's ethertype here: IEEE 802's local experimental one.
    static let ethertype: UInt64 = 0x88b5

    public static func isRtl8126(_ f: PCIFunction) -> Bool { f.vendor == 0x10ec && f.device == 0x8126 }

    let chip: Chip
    let pci: PCIBus, function: PCIFunction
    let memory: Handle, stream: Handle
    let base: UInt64
    var bus: [UInt64] = []
    var receiveNext = 0, transmitNext = 0
    public let revision: String
    public let mac: [UInt8]
    /// What starting the chip did with Realtek's code (rge(3)): `loaded`, `held` or `none`.
    public var macCode: String { chip.macCode }
    public var phyCode: String { chip.phyCode }
    /// Frames received that were not the probe's (the LAN's, in a loopback that still listens to it).
    public private(set) var others = 0

    public init(bus pci: PCIBus, function f: PCIFunction) throws(Status) {
        self.pci = pci
        function = f
        let regs = try pci.mapBAR(f, 2)
        chip = Chip(Registers(base: regs))
        guard let name = chip.revisionName else { throw .unsupported }
        revision = name
        try chip.initialize()
        mac = chip.readAddress()
        chip.setAddress(mac)
        memory = try Memory.create(pages: Self.pages + 1, eager: true)
        base = try Memory.map(memory, length: (Self.pages + 1) * 4096, Prot.read | Prot.write)
        stream = try pci.stream(f)
        let list = base + Self.pages * 4096
        guard let out = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(list)) else { throw .invalid }
        _ = try Stream.attach(stream, memory, length: Self.pages * 4096, addresses: out)
        var i: UInt64 = 0
        while i < Self.pages { bus.append(load64(list + i * 8)); i += 1 }
        var d = 0
        while d < Self.count { post(d); d += 1 }
        store32(ring(1) + UInt64(Self.count - 1) * 32, 0x4000_0000)                              // the last transmit descriptor: EOR, ours
        ath_dma_barrier()
        try chip.start(receive: bus[0], transmit: bus[1], maxFrame: Int(Self.bufferSize))
        chip.regs.store32(Chip.Reg.imr, 0)                                                       // polled: no interrupt wanted
    }

    func ring(_ which: UInt64) -> UInt64 { base + which * 4096 }
    func receiveBuffer(_ i: Int) -> (at: UInt64, bus: UInt64) {
        let page = 2 + UInt64(i) / 2, offset = UInt64(i % 2) * Self.bufferSize
        return (base + page * 4096 + offset, bus[Int(page)] + offset)
    }
    func store32(_ at: UInt64, _ v: UInt64) { mmioWrite(at, width: 4, v & 0xffff_ffff) }
    func load32At(_ at: UInt64) -> UInt64 { mmioRead(at, width: 4) }

    /// Receive descriptor `i` given to the chip: its buffer, then OWN after a barrier.
    func post(_ i: Int) {
        let d = ring(0) + UInt64(i) * 32
        store64(d + 16, receiveBuffer(i).bus)
        store32(d + 24, 0)
        ath_dma_barrier()
        store32(d + 28, 0x8000_0000 | (i == Self.count - 1 ? 0x4000_0000 : 0) | Self.bufferSize)
    }

    /// The link as the PHY reports it.
    public var link: (up: Bool, mbps: Int) { chip.link }

    /// Sends one frame to the chip's own address, `nonce` in it, and waits up to `milliseconds` for it to come back. Whether it did.
    func echo(_ nonce: UInt64, milliseconds: Int64) -> Bool {
        let tx = base + 10 * 4096
        var k: UInt64 = 0
        for b in mac { store8(tx + k, UInt64(b)); k += 1 }
        for b in mac { store8(tx + k, UInt64(b)); k += 1 }
        store8(tx + 12, Self.ethertype >> 8); store8(tx + 13, Self.ethertype & 0xff)
        k = 14
        while k < 60 { store8(tx + k, (nonce &+ k &* 13) & 0xff); k += 1 }
        let d = ring(1) + UInt64(transmitNext) * 32
        store64(d + 8, bus[10])
        store32(d + 4, 0)
        ath_dma_barrier()
        store32(d, 0x8000_0000 | 0x2000_0000 | 0x1000_0000 | (transmitNext == Self.count - 1 ? 0x4000_0000 : 0) | 60)
        ath_dma_barrier()
        chip.kickTransmit()
        transmitNext = (transmitNext + 1) % Self.count
        let end = Clock.monotonic() + milliseconds * 1_000_000
        while Clock.monotonic() < end {
            let r = ring(0) + UInt64(receiveNext) * 32
            let status = load32At(r + 28)
            if status & 0x8000_0000 != 0 { continue }
            ath_dma_barrier()
            let length = status & 0x3fff
            let at = receiveBuffer(receiveNext).at
            var ours = length >= 60 && load8(at + 12) == Self.ethertype >> 8 && load8(at + 13) == Self.ethertype & 0xff
            k = 14
            while ours, k < 60 { if load8(at + k) != (nonce &+ k &* 13) & 0xff { ours = false }; k += 1 }
            post(receiveNext)
            receiveNext = (receiveNext + 1) % Self.count
            if ours { return true }
            others += 1
        }
        return false
    }

    /// A frame sent and received without the LAN: "MAC" or "PHY", the loopback it came back through, or nil. The chip is left as it was,
    /// autonegotiating again.
    public func loopback() -> String? {
        let normal = UInt64(chip.regs.load32(Chip.Reg.txCfg))
        chip.regs.store32(Chip.Reg.txCfg, UInt32(truncatingIfNeeded: normal | 0x0006_0000))
        var how: String? = nil
        if echo(0x5a, milliseconds: 500) { how = "MAC" }
        chip.regs.store32(Chip.Reg.txCfg, UInt32(truncatingIfNeeded: normal))
        if how == nil {
            chip.writePHY(Chip.mii(0), 0x4000 | 0x0040 | 0x0100)                                // loopback, 1000 Mb/s, full duplex
            sleep(until: Clock.monotonic() + 100_000_000)
            if echo(0xa7, milliseconds: 1000) { how = "PHY" }
            chip.autonegotiate()
        }
        return how
    }

    /// Receive and transmit off, the chip reset and its bus mastering off: it reaches no memory of this program after.
    public func stop() {
        chip.regs.store32(Chip.Reg.imr, 0)
        chip.regs.store8(Chip.Reg.cmd, 0)
        _ = try? chip.hardwareReset()
        function.write(4, width: 2, function.read(4, width: 2) & ~4)
    }

    /// `aa:bb:cc:dd:ee:ff`.
    public static func address(_ mac: [UInt8]) -> String {
        var out = ""
        var i = 0
        while i < mac.count {
            if i > 0 { out += ":" }
            if mac[i] < 16 { out += "0" }
            out += String(mac[i], radix: 16)
            i += 1
        }
        return out
    }
}
