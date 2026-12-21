// [BM] PCI on Athanor: the functions of bus 0 found through the firmware's ECAM (the MCFG table), reached by Windows of the root lease; a function's
// BARs (sized, then mapped as Device memory), its capability list, and the interrupt it raises. The firmware has placed the BARs; nothing here
// moves one. QEMU's machines have the one root bus (a bridge's secondary buses are not walked).
import Sys
import Virtio

public struct PCIFunction {
    public var slot: UInt64, function: UInt64
    public var config: UInt64                                  // the function's 4 KiB of configuration space, mapped
    public var vendor: UInt16, device: UInt16
    public var classCode: UInt32                               // class, subclass, program interface

    public func read(_ offset: Int, width: Int) -> UInt64 { mmioRead(config + UInt64(offset), width: width) }
    public func write(_ offset: Int, width: Int, _ value: UInt64) { mmioWrite(config + UInt64(offset), width: width, value) }
    /// The requester id of the function (bus 0).
    public var requester: UInt64 { slot << 3 | function }
}

public final class PCIBus {
    let lease: Handle
    var ecam: UInt64 = 0
    public private(set) var functions: [PCIFunction] = []
    /// Each function's MSI-X table, mapped by `messageLine`: where `steer` rewrites an entry.
    var msixTables: [(requester: UInt64, table: UInt64)] = []

    public init(lease: consuming Handle) throws(Status) {
        self.lease = lease
        let rsdp = try Lease.rsdp()
        ecam = try Self.findEcam(self.lease, rsdp: rsdp)
        let config = try Self.map(self.lease, ecam, 1 << 20)
        var slot: UInt64 = 0
        while slot < 32 {
            var fn: UInt64 = 0
            while fn < 8 {
                let at = config + (slot << 15 | fn << 12)
                let id = mmioRead(at, width: 4)
                if id & 0xffff != 0xffff {
                    functions.append(PCIFunction(slot: slot, function: fn, config: at, vendor: UInt16(id & 0xffff), device: UInt16(id >> 16),
                                                 classCode: UInt32(mmioRead(at + 8, width: 4) >> 8)))
                    if fn == 0, mmioRead(at + 0xc, width: 4) >> 16 & 0x80 == 0 { break }          // a single-function device
                } else if fn == 0 { break }
                fn += 1
            }
            slot += 1
        }
    }

    /// A window on `[phys, phys + length)` mapped here: the address of `phys`.
    static func map(_ lease: borrowing Handle, _ phys: UInt64, _ length: UInt64) throws(Status) -> UInt64 {
        let base = phys & ~4095
        let size = (phys + length + 4095) & ~4095 - base
        let w = try Lease.window(lease, base: base, length: size)
        let at = try Windows.map(w, length: size)
        return at + (phys & 4095)
    }

    /// RSDP -> XSDT -> MCFG: the first ECAM segment's base.
    static func findEcam(_ lease: borrowing Handle, rsdp: UInt64) throws(Status) -> UInt64 {
        guard rsdp != 0 else { throw .invalid }
        let r = try map(lease, rsdp, 36)
        let xsdt = deviceRead64(r + 24)
        guard xsdt != 0 else { throw .invalid }
        let table = try map(lease, xsdt, deviceRead32(try map(lease, xsdt, 36) + 4))
        var i: UInt64 = 36
        while i + 8 <= deviceRead32(table + 4) {
            let entry = deviceRead64(table + i)
            let h = try map(lease, entry, 64)
            if deviceRead32(h) == 0x4746_434d { return deviceRead64(h + 44) }                 // "MCFG"
            i += 8
        }
        throw .invalid
    }

    /// The function's BAR `index`: where the firmware put it and its size, probed with memory decoding off. (0, 0) if unused or I/O.
    public func bar(_ f: PCIFunction, _ index: Int) -> (base: UInt64, size: UInt64) {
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
        let (base, size) = bar(f, index)
        guard base != 0, size != 0 else { throw .invalid }
        f.write(4, width: 2, f.read(4, width: 2) | 6)                                            // memory space, bus master
        return try Self.map(lease, base, size)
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
        #if arch(arm64)
        return (32 + 3 + f.slot % 4, true, false)
        #else
        return (f.read(0x3c, width: 1), true, true)
        #endif
    }

    /// A Line on the function's interrupt (the root lease needs MANAGE).
    public func line(_ f: PCIFunction) throws(Status) -> Handle {
        let i = interrupt(f)
        f.write(4, width: 2, f.read(4, width: 2) & ~0x400)                                       // INTx on
        return try Line.make(lease, number: i.number, level: i.level, activeLow: i.activeLow)
    }

    public func stream(_ f: PCIFunction) throws(Status) -> Handle { try Stream.make(lease, requester: f.requester) }

    /// The offset of the function's capability `id` (5 MSI, 0x11 MSI-X), or nil.
    public func capability(_ f: PCIFunction, _ id: UInt64) -> Int? {
        for at in capabilities(f) where f.read(at, width: 1) == id { return at }
        return nil
    }

    /// A message Line for the function: MSI-X with up to `vectors` vectors where it has MSI-X, else MSI with one. The kernel's vectors are
    /// written into the device's MSI-X table or MSI capability and enabled, and INTx is turned off; the vectors made, each raising its bit
    /// of the line. nil if the function has neither or the kernel makes no message lines here (the caller keeps INTx).
    public func messageLine(_ f: PCIFunction, vectors: Int = 1) throws(Status) -> MessageLine? {
        do throws(Status) {
            if let at = capability(f, 0x11) {
                let control = f.read(at + 2, width: 2)
                let count = min(max(vectors, 1), Int(control & 0x7ff) + 1)
                let where_ = f.read(at + 4, width: 4)
                let made = try Line.message(lease, requester: f.requester, msix: true, count: count)
                let table = try mapBAR(f, Int(where_ & 7)) + (where_ & ~7)
                let requester = f.requester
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
                let made = try Line.message(lease, requester: f.requester, msix: false, count: 1)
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
            var table: UInt64 = 0
            for t in msixTables where t.requester == f.requester { table = t.table }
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
            var table: UInt64 = 0
            for t in msixTables where t.requester == f.requester { table = t.table }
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

/// A BAR's registers as virtio's Window: a base and one access of the width asked.
public final class BARWindow: Window {
    let base: UInt64
    public init(base: UInt64) { self.base = base }
    public func read(_ offset: Int, width: Int) -> UInt64 { mmioRead(base + UInt64(offset), width: width) }
    public func write(_ offset: Int, width: Int, _ value: UInt64) { mmioWrite(base + UInt64(offset), width: width, value) }
}
