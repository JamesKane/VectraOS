// [BM] A frame an RTL8126 sends to its own address and gets back without the LAN, over rge(3)'s chip and rings (drivers/net/rge/lib, compiled
// into this program): the MAC's loopback first (TXCFG's loopback-test bits, as FreeBSD's re(4) sets them for its diagnostic,
// RL_LOOPTEST_ON_CPLUS), then the PHY's (the MII control register's loopback bit, IEEE 802.3 22.2.4.1.2), then back to normal and
// autonegotiation. Polled: the chip's interrupts are masked.
import DriverHost
import Sys

final class Nic {
    /// A frame's ethertype here: IEEE 802's local experimental one.
    static let ethertype: UInt16 = 0x88b5

    let chip: Chip
    let rings: Rings
    let config: Registers
    let revision: String
    let mac: [UInt8]
    /// Frames received that were not the probe's (the LAN's, in a loopback that still listens to it).
    private(set) var others = 0

    init(_ f: GrantedFunction) throws(Status) {
        var resources = DeviceResources(f)
        guard let stream = resources.takeBTI() else { throw .notFound }
        config = try resources.mapConfig()
        config.store16(4, config.load16(4) | 6)                                                  // memory space, bus master
        chip = Chip(try resources.map(bar: 2))
        guard let name = chip.revisionName else { throw .notSupported }
        revision = name
        try chip.initialize()
        mac = chip.readAddress()
        chip.setAddress(mac)
        rings = try Rings(chip: chip, memory: PinnedMemory(bti: stream))
        try chip.start(receive: rings.receiveRingBus, transmit: rings.transmitRingBus, maxFrame: Rings.bufferSize)
        chip.regs.store32(Chip.Reg.imr, 0)
    }

    /// Sends one frame to the chip's own address, `nonce` in it, and waits up to `milliseconds` for it to come back. Whether it did.
    func echo(_ nonce: Int, milliseconds: Int64) -> Bool {
        var frame = mac + mac
        frame.append(UInt8(Self.ethertype >> 8))
        frame.append(UInt8(Self.ethertype & 0xff))
        for k in 14..<60 { frame.append(UInt8(truncatingIfNeeded: nonce &+ k &* 13)) }
        guard rings.transmit(frame) else { return false }
        let end = Clock.monotonic() + milliseconds * 1_000_000
        var back = false
        while !back, Clock.monotonic() < end {
            rings.service { frames in
                for f in frames {
                    var ours = f.count >= 56
                    if ours { for k in 12..<min(f.count, frame.count) where f[k] != frame[k] { ours = false } }
                    if ours { back = true } else { others += 1 }
                }
            }
        }
        return back
    }

    /// "MAC" or "PHY", the loopback a frame came back through, or nil. The chip is left as it was, autonegotiating again.
    func loopback() -> String? {
        let normal = chip.regs.load32(Chip.Reg.txCfg)
        chip.regs.store32(Chip.Reg.txCfg, normal | 0x0006_0000)
        var how: String? = nil
        if echo(0x5a, milliseconds: 500) { how = "MAC" }
        chip.regs.store32(Chip.Reg.txCfg, normal)
        if how == nil {
            chip.writePHY(Chip.mii(0), 0x4000 | 0x0040 | 0x0100)                                // loopback, 1000 Mb/s, full duplex
            sleep(until: Clock.monotonic() + 100_000_000)
            if echo(0xa7, milliseconds: 1000) { how = "PHY" }
            chip.autonegotiate()
        }
        return how
    }

    /// Receive and transmit off, the chip reset and its bus mastering off: it reaches no memory of this program after.
    func stop() {
        chip.regs.store32(Chip.Reg.imr, 0)
        chip.regs.store8(Chip.Reg.cmd, 0)
        _ = try? chip.hardwareReset()
        config.store16(4, config.load16(4) & ~4)
    }

    /// `aa:bb:cc:dd:ee:ff`.
    var address: String {
        var out = ""
        for (i, b) in mac.enumerated() {
            if i > 0 { out += ":" }
            if b < 16 { out += "0" }
            out += String(b, radix: 16)
        }
        return out
    }
}
