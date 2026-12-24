// [BM] The firmware's ECAM (the MCFG table: PCI Firmware 3.0 §4.1.2) and the walk of a segment's buses through it (PCI Local Bus 3.0 §6.1,
// PCI-to-PCI Bridge 1.2 §3.2, PCI Express Base §7.5.3.2): only buses an allocation decodes are ever read, since a configuration read outside
// one may never complete (the Sky1's core stalls on it). Pure code, no imports: PCI.swift reads through windows, and the host tests through a
// table of their own (tests/EcamTests.swift).

/// One MCFG allocation: buses `start` through `end` of PCI segment `segment`, bus b's configuration space at `base + (b << 20)`.
public struct EcamRange: Equatable {
    public var base: UInt64
    public var segment: UInt64
    public var start: UInt64
    public var end: UInt64

    public init(base: UInt64, segment: UInt64, start: UInt64, end: UInt64) {
        self.base = base; self.segment = segment; self.start = start; self.end = end
    }

    public func covers(_ bus: UInt64) -> Bool { bus >= start && bus <= end }

    /// Where bus `bus`'s 1 MiB of configuration space is, or nil if this allocation does not decode it.
    public func busAddress(_ bus: UInt64) -> UInt64? { covers(bus) ? base + (bus << 20) : nil }

    /// The allocations of an MCFG table (its bytes, the header included): 16 bytes each from offset 44.
    public static func parse(_ mcfg: [UInt8]) -> [EcamRange] {
        func word(_ at: Int, _ bytes: Int) -> UInt64 {
            var v: UInt64 = 0, i = bytes - 1
            while i >= 0 { v = v << 8 | UInt64(mcfg[at + i]); i -= 1 }
            return v
        }
        guard mcfg.count >= 44 else { return [] }
        let length = min(Int(word(4, 4)), mcfg.count)
        var out: [EcamRange] = []
        var at = 44
        while at + 16 <= length {
            let r = EcamRange(base: word(at, 8), segment: word(at + 8, 2), start: word(at + 10, 1), end: word(at + 11, 1))
            if r.base != 0, r.start <= r.end { out.append(r) }
            at += 16
        }
        return out
    }
}

/// A function the walk found: which allocation reaches it, where it is, and its header type (without the multi-function bit: 0 a device,
/// 1 a PCI-to-PCI bridge).
public struct EcamFunction: Equatable {
    public var range: Int
    public var segment: UInt64, bus: UInt64, slot: UInt64, function: UInt64
    public var header: UInt64

    public init(range: Int, segment: UInt64, bus: UInt64, slot: UInt64, function: UInt64, header: UInt64) {
        self.range = range; self.segment = segment; self.bus = bus; self.slot = slot; self.function = function; self.header = header
    }

    /// The requester id: bus << 8 | device << 3 | function.
    public var requester: UInt64 { bus << 8 | slot << 3 | function }
}

public enum EcamWalk {
    /// Every function each allocation reaches from its start bus, the allocations in the table's order and each one's in
    /// bus, device and function order: devices are numbered in it (`ether0`, `sdN0`), so it is the firmware's, not the bus numbers'. A bridge's secondary bus is
    /// followed when its allocation decodes it and it is above the bridge's own bus, each bus once (a firmware loop cannot hang it). Below a PCI
    /// Express root port or switch downstream port the link has one device, number 0 (PCI Express Base §7.3.1), so only it is read there.
    /// `read(range, bus, slot, function, offset)` reads the 32-bit register at `offset` of a function on a bus that `ranges[range]` covers;
    /// the walk asks for no other.
    public static func walk(_ ranges: [EcamRange], read: (Int, UInt64, UInt64, UInt64, Int) -> UInt32) -> [EcamFunction] {
        var found: [EcamFunction] = []
        var r = 0
        while r < ranges.count {
            let range = ranges[r]
            var visited: [UInt64] = []
            var pending: [(bus: UInt64, onlyZero: Bool)] = [(range.start, false)]
            while let next = pending.popLast() {
                let bus = next.bus
                guard range.covers(bus), !visited.contains(bus) else { continue }
                visited.append(bus)
                var slot: UInt64 = 0
                while slot < (next.onlyZero ? 1 : 32) {
                    let id = read(r, bus, slot, 0, 0)
                    if id & 0xffff == 0xffff { slot += 1; continue }
                    let multi = read(r, bus, slot, 0, 0xc) >> 16 & 0x80 != 0
                    var fn: UInt64 = 0
                    while fn < (multi ? 8 : 1) {
                        if read(r, bus, slot, fn, 0) & 0xffff != 0xffff {
                            let header = UInt64(read(r, bus, slot, fn, 0xc) >> 16 & 0x7f)
                            found.append(EcamFunction(range: r, segment: range.segment, bus: bus, slot: slot, function: fn, header: header))
                            if header == 1 {
                                let secondary = UInt64(read(r, bus, slot, fn, 0x18) >> 8 & 0xff)
                                if secondary > bus, range.covers(secondary) {
                                    pending.append((secondary, isPortWithOneDevice({ read(r, bus, slot, fn, $0) })))
                                }
                            }
                        }
                        fn += 1
                    }
                    slot += 1
                }
            }
            r += 1
        }
        found.sort { a, b in
            if a.range != b.range { return a.range < b.range }
            if a.bus != b.bus { return a.bus < b.bus }
            if a.slot != b.slot { return a.slot < b.slot }
            return a.function < b.function
        }
        return found
    }

    /// Whether a bridge is a PCI Express root port (type 4) or downstream port (type 6): its PCI Express capability's device/port type.
    static func isPortWithOneDevice(_ read: (Int) -> UInt32) -> Bool {
        guard read(4) >> 16 & 0x10 != 0 else { return false }                                   // no capability list
        var at = Int(read(0x34) & 0xfc), seen = 0
        while at != 0, seen < 48 {
            let head = read(at)
            if head & 0xff == 0x10 { let type = head >> 20 & 0xf; return type == 4 || type == 6 }
            at = Int(head >> 8 & 0xfc); seen += 1
        }
        return false
    }
}
