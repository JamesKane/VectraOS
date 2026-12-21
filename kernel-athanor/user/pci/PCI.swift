// [BM] PCI on Athanor: the functions the firmware's ECAM reaches (every allocation of the MCFG table, and the buses behind bridges: Ecam.swift),
// read through Windows of the root lease; a function's BARs (sized, then mapped as Device memory), its capability list, and the interrupt it
// raises. The firmware has placed the BARs and numbered the buses; nothing here moves one. Only the bus manager walks the bus with the root
// lease (BusManager.swift); a driver's PCIBus holds only the functions it was handed (`init(granted:)`), each through its own Windows.
import Sys
import Virtio

public struct PCIFunction {
    public var segment: UInt64, bus: UInt64
    public var slot: UInt64, function: UInt64
    public var config: UInt64                                  // the function's 4 KiB of configuration space, mapped
    public var vendor: UInt16, device: UInt16
    public var classCode: UInt32                               // class, subclass, program interface
    public var header: UInt64                                  // the header type without the multi-function bit: 0 a device, 1 a bridge
    public var physical: UInt64 = 0                            // where its configuration space is (the bus manager's; 0 in a driver)

    public func read(_ offset: Int, width: Int) -> UInt64 { mmioRead(config + UInt64(offset), width: width) }
    public func write(_ offset: Int, width: Int, _ value: UInt64) { mmioWrite(config + UInt64(offset), width: width, value) }
    /// The requester id of the function: bus << 8 | device << 3 | function (a Stream's identity).
    public var requester: UInt64 { bus << 8 | slot << 3 | function }
    /// The requester id with the function's segment in bits 16 to 31: what a message Line is made for (ath-lease(2)).
    public var messageRequester: UInt64 { segment << 16 | requester }
    /// `bb:d.f`, in hex: the bus in two digits.
    public var place: String { (bus < 16 ? "0" : "") + String(bus, radix: 16) + ":" + String(slot, radix: 16) + "." + String(function, radix: 16) }
}

public final class PCIBus {
    /// The lease the bus is read through (the root lease, the bus manager's); 0 for a driver's bus of granted functions.
    let lease: UInt64
    let ownsLease: Bool
    /// A granted bus: what was handed over for each function, in `functions`' order.
    var grants: [GrantedFunction] = []
    /// The firmware's ECAM allocations (MCFG), in table order.
    public private(set) var ranges: [EcamRange] = []
    public internal(set) var functions: [PCIFunction] = []
    /// Each function's MSI-X table, mapped by `messageLine`: where `steer` rewrites an entry.
    var msixTables: [(requester: UInt64, table: UInt64)] = []
    /// Why the kernel made no message line at the last `messageLine` that fell back to INTx for that (nil: it was not asked, or it made one).
    public internal(set) var messageRefusal: Status? = nil

    /// A bus with no lease and no functions yet (a driver's, filled from its grant).
    init(empty: ()) { lease = 0; ownsLease = false }

    public convenience init(lease: consuming Handle) throws(Status) { try self.init(leaseRaw: lease.release(), owns: true) }

    /// The bus read through the lease `leaseRaw` (which the caller keeps unless `owns`).
    public init(leaseRaw: UInt64, owns: Bool) throws(Status) {
        lease = leaseRaw; ownsLease = owns
        let rsdp = try Lease.rsdp()
        ranges = EcamRange.parse(try Self.table(raw: lease, rsdp: rsdp, 0x4746_434d))
        guard !ranges.isEmpty else { throw .invalid }
        // Each bus's 1 MiB is mapped the first time the walk reads it; the walk reads only buses an allocation decodes.
        var mapped: [(range: Int, bus: UInt64, at: UInt64)] = []
        var failure: Status? = nil
        let l = lease, all = ranges
        func busAt(_ r: Int, _ bus: UInt64) -> UInt64? {
            for m in mapped where m.range == r && m.bus == bus { return m.at }
            guard failure == nil, let phys = all[r].busAddress(bus) else { return nil }
            do throws(Status) {
                let at = try Self.map(raw: l, phys, 1 << 20)
                mapped.append((r, bus, at))
                return at
            } catch { failure = error; return nil }
        }
        let found = EcamWalk.walk(all) { r, bus, slot, fn, offset in
            guard let at = busAt(r, bus) else { return 0xffff_ffff }
            return UInt32(truncatingIfNeeded: mmioRead(at + (slot << 15 | fn << 12) + UInt64(offset), width: 4))
        }
        if let failure { throw failure }
        for e in found {
            guard let base = busAt(e.range, e.bus) else { continue }
            let at = base + (e.slot << 15 | e.function << 12)
            let id = mmioRead(at, width: 4)
            functions.append(PCIFunction(segment: e.segment, bus: e.bus, slot: e.slot, function: e.function, config: at, vendor: UInt16(id & 0xffff),
                                         device: UInt16(id >> 16), classCode: UInt32(mmioRead(at + 8, width: 4) >> 8), header: e.header,
                                         physical: all[e.range].busAddress(e.bus)! + (e.slot << 15 | e.function << 12)))
        }
    }

    deinit { if ownsLease { _ = sys(Call.capClose, lease) } }


    static func map(raw lease: UInt64, _ phys: UInt64, _ length: UInt64) throws(Status) -> UInt64 {
        let base = phys & ~4095
        let size = (phys + length + 4095) & ~4095 - base
        let r = sys(Call.lease, 1, lease, base, size)
        try r.check()
        let w = Handle(raw: r.r1)
        let at = try Windows.map(w, length: size)
        return at + (phys & 4095)
    }

    /// The bytes (at most 4 KiB) of the firmware's ACPI table whose signature, read as a little-endian word, is `signature` ("IORT" is
    /// 0x5452_4f49); `invalid` if the XSDT lists none.
    public func acpiTable(_ signature: UInt64) throws(Status) -> [UInt8] {
        guard lease != 0 else { throw .noRights }
        return try Self.table(raw: lease, rsdp: try Lease.rsdp(), signature)
    }

    /// `[physical, physical + length)` mapped here through a window of the root lease (Device memory): the address of `physical`.
    public func window(_ physical: UInt64, _ length: UInt64) throws(Status) -> UInt64 {
        guard lease != 0 else { throw .noRights }
        return try Self.map(raw: lease, physical, length)
    }

    static func table(raw lease: UInt64, rsdp: UInt64, _ signature: UInt64) throws(Status) -> [UInt8] {
        guard rsdp != 0 else { throw .invalid }
        let r = try map(raw: lease, rsdp, 36)
        let xsdt = deviceRead64(r + 24)
        guard xsdt != 0 else { throw .invalid }
        let table = try map(raw: lease, xsdt, deviceRead32(try map(raw: lease, xsdt, 36) + 4))
        var i: UInt64 = 36
        while i + 8 <= deviceRead32(table + 4) {
            let entry = deviceRead64(table + i)
            let h = try map(raw: lease, entry, 64)
            if deviceRead32(h) == signature {
                let length = min(deviceRead32(h + 4), 4096)
                let m = try map(raw: lease, entry, length)
                var bytes: [UInt8] = []
                var k: UInt64 = 0
                while k < length { bytes.append(UInt8(truncatingIfNeeded: deviceRead8(m + k))); k += 1 }
                return bytes
            }
            i += 8
        }
        throw .invalid
    }

    /// The function's BAR `index`: where the firmware put it and its size, probed with memory decoding off (by the bus manager; a driver's
    /// bus answers what it was handed, and probes nothing). (0, 0) if unused or I/O.
    public func bar(_ f: PCIFunction, _ index: Int) -> (base: UInt64, size: UInt64) {
        if lease == 0 {
            guard let g = grant(f) else { return (0, 0) }
            for b in grants[g].bars where b.index == index { return (b.base, b.size) }
            return (0, 0)
        }
        let at = 0x10 + index * 4
        let command = f.read(4, width: 2)
        f.write(4, width: 2, command & ~7)
        defer { f.write(4, width: 2, command) }
        let low = f.read(at, width: 4)
        guard low & 1 == 0 else { return (0, 0) }
        let is64 = low & 6 == 4
        let high = is64 ? f.read(at + 4, width: 4) : 0
        f.write(at, width: 4, 0xffff_ffff)
        if is64 { f.write(at + 4, width: 4, 0xffff_ffff) }
        let sizeLow = f.read(at, width: 4) & 0xffff_fff0
        let sizeHigh = is64 ? f.read(at + 4, width: 4) : 0xffff_ffff
        f.write(at, width: 4, low)
        if is64 { f.write(at + 4, width: 4, high) }
        let mask = sizeHigh << 32 | sizeLow
        guard mask != 0 else { return (0, 0) }
        return ((high << 32 | low) & ~0xf, (~mask &+ 1) & (is64 ? ~0 : 0xffff_ffff))
    }

    /// BAR `index` mapped here; its address.
    public func mapBAR(_ f: PCIFunction, _ index: Int) throws(Status) -> UInt64 {
        let at = try barAddress(f, index, through: lease)
        f.write(4, width: 2, f.read(4, width: 2) | 6)                                            // memory space, bus master
        return at
    }

    /// BAR `index` mapped here, through a window of `lease` (a driver's bus: the BAR's granted window, mapped once).
    func barAddress(_ f: PCIFunction, _ index: Int, through lease: UInt64) throws(Status) -> UInt64 {
        if self.lease == 0 {
            guard let g = grant(f) else { throw .invalid }
            var k = 0
            while k < grants[g].bars.count {
                let b = grants[g].bars[k]
                if b.index == index {
                    if b.at == 0 {
                        let first = b.base & ~4095
                        let r = sys(Call.vmMap, Process.own, b.window, 0, (b.base + b.size + 4095) & ~4095 - first, 0, Prot.read | Prot.write)
                        try r.check()
                        grants[g].bars[k].at = r.r1 + (b.base - first)
                    }
                    return grants[g].bars[k].at
                }
                k += 1
            }
            throw .invalid
        }
        let (base, size) = bar(f, index)
        guard base != 0, size != 0 else { throw .invalid }
        return try Self.map(raw: lease, base, size)
    }

    /// The offsets of the function's capabilities.
    public func capabilities(_ f: PCIFunction) -> [Int] {
        var list: [Int] = []
        guard f.read(6, width: 2) & 0x10 != 0 else { return list }
        var at = Int(f.read(0x34, width: 1) & 0xfc)
        while at != 0, list.count < 48 { list.append(at); at = Int(f.read(at + 1, width: 1) & 0xfc) }
        return list
    }

    /// The interrupt the function's INTA pin raises: the controller's input (amd64: the firmware wrote it in the Interrupt Line register;
    /// arm64: QEMU virt swizzles a slot's INTA onto four SPIs from id 35) and how it is signalled.
    public func interrupt(_ f: PCIFunction) -> (number: UInt64, level: Bool, activeLow: Bool) {
        if lease == 0, let g = grant(f) { return (grants[g].number, true, false) }
        #if arch(arm64)
        return (32 + 3 + f.slot % 4, true, false)
        #else
        return (f.read(0x3c, width: 1), true, true)
        #endif
    }

    /// A Line on the function's interrupt (the root lease needs MANAGE).
    /// A driver's bus: the wired Line handed over for the function's interrupt, once for each interrupt (`busy` after, or when another
    /// program holds it: one Line to an interrupt).
    public func line(_ f: PCIFunction) throws(Status) -> Handle {
        let i = interrupt(f)
        if lease == 0 {
            var k = 0
            while k < grants.count {
                if grants[k].kind == .wired, grants[k].number == i.number, grants[k].line != 0 {
                    let raw = grants[k].line
                    grants[k].line = 0
                    f.write(4, width: 2, f.read(4, width: 2) & ~0x400)                           // INTx on
                    return Handle(raw: raw)
                }
                k += 1
            }
            throw .busy
        }
        f.write(4, width: 2, f.read(4, width: 2) & ~0x400)                                       // INTx on
        let r = sys(Call.lease, 2, lease, i.number, (i.level ? 1 : 0) | (i.activeLow ? 2 : 0))
        try r.check()
        return Handle(raw: r.r1)
    }

    /// The function's Stream (a driver's bus: the one handed over, once; `busy` after).
    public func stream(_ f: PCIFunction) throws(Status) -> Handle {
        if lease == 0 {
            guard let g = grant(f), grants[g].stream != 0 else { throw .busy }
            let raw = grants[g].stream
            grants[g].stream = 0
            return Handle(raw: raw)
        }
        let r = sys(Call.lease, 5, lease, f.requester)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// The offset of the function's capability `id` (5 MSI, 0x11 MSI-X), or nil.
    public func capability(_ f: PCIFunction, _ id: UInt64) -> Int? {
        for at in capabilities(f) where f.read(at, width: 1) == id { return at }
        return nil
    }

    /// A message Line for the function: MSI-X with up to `vectors` vectors where it has MSI-X, else MSI with one. The kernel's vectors are
    /// written into the device's MSI-X table or MSI capability and enabled, and INTx is turned off; the vectors made, each raising its bit
    /// of the line. nil if the function has neither or the kernel makes no message lines here (the caller keeps INTx).
    public func messageLine(_ f: PCIFunction, vectors: Int = 1) throws(Status) -> MessageLine? {
        if lease == 0 {                                                                           // a driver's: the line handed over, once
            messageRefusal = nil
            guard let g = grant(f) else { throw .invalid }
            let k = grants[g].kind
            guard k == .msi || k == .msix, grants[g].line != 0 else {
                if grants[g].refusal != 0 { messageRefusal = Status(rawValue: grants[g].refusal) }
                return nil
            }
            let raw = grants[g].line
            grants[g].line = 0
            var out: [Line.Vector] = []
            var i = 0
            while i < grants[g].vectors { out.append(Line.Vector(address: 0, data: 0, core: grants[g].core)); i += 1 }
            return MessageLine(line: Handle(raw: raw), vectors: out)
        }
        return try messageLine(f, vectors: vectors, lease: lease)
    }

    /// A message Line for the function made from `lease` (the bus manager's: a grant's own lease), written into the device as `messageLine` says.
    func messageLine(_ f: PCIFunction, vectors: Int, lease: UInt64) throws(Status) -> MessageLine? {
        messageRefusal = nil
        do throws(Status) {
            if let at = capability(f, 0x11) {
                let control = f.read(at + 2, width: 2)
                let count = min(max(vectors, 1), Int(control & 0x7ff) + 1)
                let where_ = f.read(at + 4, width: 4)
                let made = try Line.message(raw: lease, requester: f.messageRequester, msix: true, count: count)
                let table = try barAddress(f, Int(where_ & 7), through: lease) + (where_ & ~7)
                f.write(4, width: 2, f.read(4, width: 2) | 6)                                    // memory space, bus master
                let requester = f.messageRequester
                msixTables.removeAll { $0.requester == requester }
                msixTables.append((requester, table))
                f.write(at + 2, width: 2, control | 0xc000)                                      // enabled, the function masked while the table is written
                for (i, v) in made.vectors.enumerated() {
                    let e = table + UInt64(i * 16)
                    mmioWrite32(e, UInt32(truncatingIfNeeded: v.address)); mmioWrite32(e + 4, UInt32(truncatingIfNeeded: v.address >> 32))
                    mmioWrite32(e + 8, UInt32(truncatingIfNeeded: v.data)); mmioWrite32(e + 12, 0)                 // the vector unmasked
                }
                f.write(at + 2, width: 2, (control | 0x8000) & ~0x4000)
                f.write(4, width: 2, f.read(4, width: 2) | 0x400)                                // INTx off
                return made
            }
            if let at = capability(f, 0x05) {
                let made = try Line.message(raw: lease, requester: f.messageRequester, msix: false, count: 1)
                let control = f.read(at + 2, width: 2), wide = control & 0x80 != 0
                let v = made.vectors[0]
                f.write(at + 2, width: 2, control & ~0x71)                                       // off, one message
                f.write(at + 4, width: 4, v.address & 0xffff_ffff)
                if wide { f.write(at + 8, width: 4, v.address >> 32); f.write(at + 0xc, width: 2, v.data) } else { f.write(at + 8, width: 2, v.data) }
                if control & 0x100 != 0 { f.write(at + (wide ? 0x10 : 0xc), width: 4, 0) }      // per-vector masking: unmasked
                f.write(at + 2, width: 2, (control & ~0x70) | 1)
                f.write(4, width: 2, f.read(4, width: 2) | 0x400)
                return made
            }
        } catch {
            guard error == .unsupported || error == .limit else { throw error }
            messageRefusal = error
        }
        // INTx, then: whatever an earlier boot (a warm one) left enabled is turned off, or the device would still send messages no one takes.
        if let at = capability(f, 0x11) { f.write(at + 2, width: 2, f.read(at + 2, width: 2) & ~0xc000) }
        if let at = capability(f, 0x05) { f.write(at + 2, width: 2, f.read(at + 2, width: 2) & ~1) }
        f.write(4, width: 2, f.read(4, width: 2) & ~0x400)
        return nil
    }

    /// Masks (or unmasks) vector `bit` of the function's message interrupts in the device. The kernel never masks a message vector: a driver
    /// that polls the device, or takes it down, masks its own. MSI-X masks the table entry (Vector Control bit 0), and MSI the vector's
    /// per-vector mask bit where the capability has them; a message the device raises meanwhile is held pending and sent at the unmask. True
    /// then. False when the function's MSI cannot mask one vector: MSI is turned off as a whole instead (and on again at the unmask), and a
    /// message raised meanwhile is lost, so the driver checks the device's own state after unmasking. `invalid` for a function with no
    /// message interrupts enabled (by `messageLine`), or a vector it has not.
    @discardableResult
    public func maskVector(_ f: PCIFunction, bit: Int = 0, masked: Bool) throws(Status) -> Bool {
        if let at = capability(f, 0x11), f.read(at + 2, width: 2) & 0x8000 != 0 {
            let table = msixTable(f, at)
            guard table != 0, bit >= 0, bit <= Int(f.read(at + 2, width: 2) & 0x7ff) else { throw .invalid }
            let e = table + UInt64(bit * 16), vectorControl = mmioRead32(e + 12)
            mmioWrite32(e + 12, masked ? vectorControl | 1 : vectorControl & ~1)
            return true
        }
        guard let at = capability(f, 0x05) else { throw .invalid }
        let control = f.read(at + 2, width: 2), wide = control & 0x80 != 0
        guard bit >= 0, bit < 1 << Int(control >> 4 & 7) else { throw .invalid }                // the vectors enabled (Multiple Message Enable)
        if control & 0x100 != 0 {                                                                 // per-vector masking
            guard control & 1 != 0 else { throw .invalid }
            let maskAt = at + (wide ? 0x10 : 0xc), mask = f.read(maskAt, width: 4)
            f.write(maskAt, width: 4, masked ? mask | 1 << UInt64(bit) : mask & ~(1 << UInt64(bit)))
            return true
        }
        guard f.read(at + 4, width: 4) != 0 else { throw .invalid }                              // never programmed: nothing to turn on
        f.write(at + 2, width: 2, masked ? control & ~1 : control | 1)
        return false
    }

    /// Moves vector `bit` of the function's message Line (from `messageLine`) to `core`, and writes what the kernel answers into the device:
    /// the MSI-X entry, masked while it is written (a message meanwhile is held pending), or the MSI capability, the vector masked where the
    /// function can mask it and MSI off for the moment otherwise (a message in that moment is lost: check the device after a move).
    public func steer(_ f: PCIFunction, _ line: borrowing Handle, bit: Int = 0, core: UInt64) throws(Status) {
        let v = try Line.steer(line, bit: UInt64(bit), core: core)
        if let at = capability(f, 0x11), f.read(at + 2, width: 2) & 0x8000 != 0 {
            let table = msixTable(f, at)
            guard table != 0 else { throw .invalid }
            let e = table + UInt64(bit * 16), vectorControl = mmioRead32(e + 12)
            mmioWrite32(e + 12, vectorControl | 1)
            mmioWrite32(e, UInt32(truncatingIfNeeded: v.address)); mmioWrite32(e + 4, UInt32(truncatingIfNeeded: v.address >> 32))
            mmioWrite32(e + 8, UInt32(truncatingIfNeeded: v.data))
            mmioWrite32(e + 12, vectorControl)
            return
        }
        guard let at = capability(f, 0x05), f.read(at + 2, width: 2) & 1 != 0 else { return }               // a wired line: nothing in the device
        let control = f.read(at + 2, width: 2), wide = control & 0x80 != 0, maskable = control & 0x100 != 0
        let maskAt = at + (wide ? 0x10 : 0xc)
        let mask = maskable ? f.read(maskAt, width: 4) : 0
        if maskable { f.write(maskAt, width: 4, mask | 1) } else { f.write(at + 2, width: 2, control & ~1) }
        f.write(at + 4, width: 4, v.address & 0xffff_ffff)
        if wide { f.write(at + 8, width: 4, v.address >> 32); f.write(at + 0xc, width: 2, v.data) } else { f.write(at + 8, width: 2, v.data) }
        if maskable { f.write(maskAt, width: 4, mask) } else { f.write(at + 2, width: 2, control) }
    }
}

extension PCIBus {
    /// Where the function's MSI-X table (its capability at `at`) is mapped here: as `messageLine` recorded it, or (a driver's bus, whose
    /// table the bus manager wrote) through the granted window of the BAR that holds it. 0 if neither.
    func msixTable(_ f: PCIFunction, _ at: Int) -> UInt64 {
        for t in msixTables where t.requester == f.messageRequester { return t.table }
        guard lease == 0 else { return 0 }
        let where_ = f.read(at + 4, width: 4)
        guard let base = try? barAddress(f, Int(where_ & 7), through: 0) else { return 0 }
        msixTables.append((f.messageRequester, base + (where_ & ~7)))
        return base + (where_ & ~7)
    }

    /// The index in `grants` of the function's grant (a driver's bus).
    func grant(_ f: PCIFunction) -> Int? {
        var k = 0
        while k < grants.count { if grants[k].requester == f.messageRequester { return k }; k += 1 }
        return nil
    }
}

/// A BAR's registers as virtio's Window: a base and one access of the width asked.
public final class BARWindow: Window {
    let base: UInt64
    public init(base: UInt64) { self.base = base }
    public func read(_ offset: Int, width: Int) -> UInt64 { mmioRead(base + UInt64(offset), width: width) }
    public func write(_ offset: Int, width: Int, _ value: UInt64) { mmioWrite(base + UInt64(offset), width: width, value) }
}
