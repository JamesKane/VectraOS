// SPDX-License-Identifier: BSD-3-Clause

// Hardware as the kernel leases it (design 05): the root lease, and windows on physical ranges that vm_map maps as Device memory.

public enum Lease {
    /// The root lease (this domain needs the HARDWARE authority) and the firmware's RSDP address (0 if it gave none).
    public static func root() throws(Status) -> Handle {
        let r = sys(Call.lease, 0)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// The firmware's RSDP address (0 if it gave none), as the root lease reports it.
    public static func rsdp() throws(Status) -> UInt64 {
        let r = sys(Call.lease, 0)
        try r.check()
        _ = sys(Call.capClose, r.r1)
        return r.r2
    }

    /// A window on `[base, base + length)` (pages) of `lease`.
    public static func window(_ lease: borrowing Handle, base: UInt64, length: UInt64, type: WindowType = .device) throws(Status) -> Handle {
        let r = sys(Call.lease, 1, lease.raw, base, length, type.rawValue)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// A child lease of `lease` (which needs MANAGE): its pages, and `vectors` line vectors carved out of `lease`'s budget (0: none).
    /// `invalid` past `lease`'s whole budget, `limit` past what it can spend now. Severing `lease` severs the child, and a severed child's
    /// budget goes back to `lease`. `base` and `length` name the child's range: 0, 0 (the default) is `lease`'s whole range, and the only
    /// one built; any other answers `invalid`.
    public static func derive(_ lease: borrowing Handle, vectors: UInt64 = 0, base: UInt64 = 0, length: UInt64 = 0) throws(Status) -> Handle {
        let r = sys(Call.lease, 17, lease.raw, vectors, base, length)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// The lease's state (0 held, 1 quiescing, 2 clear), the line vectors it can still spend, and its whole vector budget.
    public static func state(_ lease: borrowing Handle) throws(Status) -> (state: UInt64, vectors: UInt64, budget: UInt64) {
        let r = sys(Call.lease, 11, lease.raw)
        try r.check()
        return (r.r1, r.r2, r.r3)
    }
}

/// The memory type of a window, and of every mapping of it: `device`, each access as the program makes it; `writeCombine`, writes in any order and
/// joined, nothing cached; `cached`, as memory is.
public enum WindowType: UInt64, Sendable { case device = 0, writeCombine, cached }

public enum Windows {
    /// A window on `length` bytes of `window` from `offset`, of `type`; `window` needs DESTROY. `busy`: a window of another type is there, or
    /// `window` is of another type and has been mapped. Of another type, it leaves `window` one that can't be mapped. It ends with `window`.
    public static func divide(_ window: borrowing Handle, offset: UInt64, length: UInt64, type: WindowType) throws(Status) -> Handle {
        let r = sys(Call.lease, 1, window.raw, offset, length, type.rawValue)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// Maps `length` bytes of `window` from `offset` into this domain, with the window's type; the address.
    public static func map(_ window: borrowing Handle, offset: UInt64 = 0, length: UInt64, writable: Bool = true) throws(Status) -> UInt64 {
        let r = sys(Call.vmMap, Process.own, window.raw, offset, length, 0, writable ? Prot.read | Prot.write : Prot.read)
        try r.check()
        Memory.mapped.wrappingAdd(1, ordering: .relaxed)
        return r.r1
    }
}

/// A device register read or written as one access of its width (a byte-wise `load32` would be four reads).
@inline(never) public func mmioRead32(_ address: UInt64) -> UInt32 {
    guard let p = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(address)) else { return 0 }
    return unsafe p.pointee
}
@inline(never) public func mmioWrite32(_ address: UInt64, _ value: UInt32) {
    guard let p = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(address)) else { return }
    unsafe p.pointee = value
}
@inline(never) public func mmioRead64(_ address: UInt64) -> UInt64 {
    UInt64(mmioRead32(address)) | UInt64(mmioRead32(address + 4)) << 32
}

/// Reads from Device memory at any alignment, as aligned 32-bit reads: a device mapping faults on an access that is not aligned to its
/// width (and the compiler merges neighbouring byte loads into one wide one), so tables read through a window go through these.
public func deviceRead8(_ address: UInt64) -> UInt64 { UInt64(mmioRead32(address & ~3) >> UInt32((address & 3) * 8) & 0xff) }
public func deviceRead32(_ address: UInt64) -> UInt64 {
    if address & 3 == 0 { return UInt64(mmioRead32(address)) }
    return deviceRead8(address) | deviceRead8(address + 1) << 8 | deviceRead8(address + 2) << 16 | deviceRead8(address + 3) << 24
}
public func deviceRead64(_ address: UInt64) -> UInt64 { deviceRead32(address) | deviceRead32(address + 4) << 32 }

public enum Line {
    /// A Line on interrupt `number` of the controller (a GIC interrupt id, an I/O APIC input): watch it in a Wait_Set (bit 0), `ack` after each event.
    public static func make(_ lease: borrowing Handle, number: UInt64, level: Bool = true, activeLow: Bool = false) throws(Status) -> Handle {
        let r = sys(Call.lease, 2, lease.raw, number, (level ? 1 : 0) | (activeLow ? 2 : 0))
        try r.check()
        return Handle(raw: r.r1)
    }
    /// What a device writes to raise one vector of a message Line, and the core the kernel steered that vector to.
    public struct Vector {
        public var address: UInt64, data: UInt64, core: UInt64
        public init(address: UInt64, data: UInt64, core: UInt64) { self.address = address; self.data = data; self.core = core }
    }
    /// A message Line for PCI function `requester`: `count` vectors (MSI: 1; MSI-X: 1 to 32), vector i raising bit i. The caller writes each
    /// vector's address and data into the device (its MSI capability or MSI-X table). Acknowledge before reading the device: a message is not held.
    public static func message(_ lease: borrowing Handle, requester: UInt64, msix: Bool, count: Int) throws(Status) -> MessageLine {
        try message(raw: lease.raw, requester: requester, msix: msix, count: count)
    }
    /// `message` from a lease the caller holds by its raw handle (the bus manager's).
    public static func message(raw lease: UInt64, requester: UInt64, msix: Bool, count: Int) throws(Status) -> MessageLine {
        var words = [UInt64](repeating: 0, count: 3 * max(count, 1))
        let r = words.withUnsafeMutableBufferPointer { b in
            sys(Call.lease, 14, lease, requester, msix ? 1 : 0, UInt64(count), UInt64(UInt(bitPattern: b.baseAddress)))
        }
        try r.check()
        var out: [Vector] = []
        for i in 0..<count { out.append(Vector(address: words[3 * i], data: words[3 * i + 1], core: words[3 * i + 2])) }
        return MessageLine(line: Handle(raw: r.r1), vectors: out)
    }
    /// Takes the event back (`bits`, 0 for all of the line's) and unmasks a wired interrupt (the device's own cause must have been cleared first).
    public static func ack(_ line: borrowing Handle, bits: UInt64 = 0) throws(Status) { try sys(Call.lease, 3, line.raw, bits).check() }
    /// Moves vector `bit` of the line (a wired line: 0) to `core`; the line needs DESTROY. For a message vector, what the device must write
    /// from now on (the caller writes it into the MSI capability or MSI-X entry; on arm64 it is what the device writes already); `busy` if a
    /// wired interrupt is in service (try again after acknowledging it).
    public static func steer(_ line: borrowing Handle, bit: UInt64 = 0, core: UInt64) throws(Status) -> Vector {
        let r = sys(Call.lease, 16, line.raw, bit, core)
        try r.check()
        return Vector(address: r.r1, data: r.r2, core: core)
    }
    /// When the last interrupt came (ns, the kernel's clock), and how many have come.
    public static func info(_ line: borrowing Handle) throws(Status) -> (time: UInt64, count: UInt64) {
        let r = sys(Call.lease, 4, line.raw)
        try r.check()
        return (r.r1, r.r2)
    }
    /// The core that took the last interrupt, whether the line is a message line, and its vectors.
    public static func detail(_ line: borrowing Handle) throws(Status) -> (core: UInt64, message: Bool, vectors: UInt64) {
        let r = sys(Call.lease, 4, line.raw)
        try r.check()
        return (r.r3 >> 32 & 0xff, r.r3 >> 40 & 1 != 0, r.r3 >> 48 & 0xff)
    }
}

/// A message Line and what its vectors are.
@frozen public struct MessageLine: ~Copyable {
    public var line: Handle
    public var vectors: [Line.Vector]
    public init(line: consuming Handle, vectors: [Line.Vector]) { self.line = line; self.vectors = vectors }
}

public enum Stream {
    /// The DMA identity of the PCI function `requester` (bus << 8 | device << 3 | function).
    public static func make(_ lease: borrowing Handle, requester: UInt64) throws(Status) -> Handle {
        let r = sys(Call.lease, 5, lease.raw, requester)
        try r.check()
        return Handle(raw: r.r1)
    }
    /// The device behind `stream` (its handle needs MANAGE) addresses the `length` bytes of RAM from physical address `base` alone, and finds the
    /// first of them at `deviceBase`: from here on `attach` gives the device's addresses, `invalid` for a page elsewhere, and contiguous memory
    /// for the stream comes from there. It only narrows: `invalid` outside what was set before, or at another offset; `busy` with pages attached.
    public static func reach(_ stream: borrowing Handle, base: UInt64, length: UInt64, deviceBase: UInt64) throws(Status) {
        try sys(Call.lease, LeaseOp.reach, stream.raw, base, length, deviceBase).check()
    }
    /// Makes `length` bytes of `memory` from `offset` reachable by the device; writes the device address of each page to `addresses`.
    @discardableResult
    public static func attach(_ stream: borrowing Handle, _ memory: borrowing Handle, offset: UInt64 = 0, length: UInt64,
                              addresses: UnsafeMutablePointer<UInt64>) throws(Status) -> UInt64 {
        let r = sys(Call.lease, 6, stream.raw, memory.raw, offset, length, UInt64(UInt(bitPattern: addresses)))
        try r.check()
        return r.r1
    }
    public static func detach(_ stream: borrowing Handle, _ memory: borrowing Handle, offset: UInt64 = 0, length: UInt64) throws(Status) {
        try sys(Call.lease, 7, stream.raw, memory.raw, offset, length).check()
    }
}

@inline(never) public func mmioWrite64(_ address: UInt64, _ value: UInt64) {
    mmioWrite32(address, UInt32(truncatingIfNeeded: value)); mmioWrite32(address + 4, UInt32(truncatingIfNeeded: value >> 32))
}

@_extern(c, "ath_mmio_read") func ath_mmio_read(_ address: UInt64, _ width: UInt64) -> UInt64
@_extern(c, "ath_mmio_write") func ath_mmio_write(_ address: UInt64, _ width: UInt64, _ value: UInt64)
@_extern(c, "ath_dma_barrier") public func ath_dma_barrier()
/// Every store made to a write-combining window before it has reached the device when it returns.
@_extern(c, "ath_combined_flush") public func ath_combined_flush()

/// One access of a device register's own width (1, 2, 4 or 8 bytes, aligned).
public func mmioRead(_ address: UInt64, width: Int) -> UInt64 { ath_mmio_read(address, UInt64(width)) }
public func mmioWrite(_ address: UInt64, width: Int, _ value: UInt64) { ath_mmio_write(address, UInt64(width), value) }

/// The boot framebuffer the loader found (the root lease asks): where it is, its size and its pixels.
public struct Framebuffer {
    public var base: UInt64, size: UInt64
    public var width: UInt64, height: UInt64, stride: UInt64
    public var bgr: Bool                                       // byte 0 is blue (format 2); else red (format 1)
}

/// A framebuffer handed over: what it is, and the Window over its pages.
@frozen public struct GrantedFramebuffer: ~Copyable {
    public var framebuffer: Framebuffer
    public var window: Handle
    public init(framebuffer: Framebuffer, window: consuming Handle) { self.framebuffer = framebuffer; self.window = window }
}

extension Framebuffer {
    /// The words of a granted framebuffer's description in the startup block's `names` (the bus manager writes it beside the window).
    public var described: String {
        "framebuffer " + String(base, radix: 16) + " " + String(size, radix: 16) + " " + String(width) + " " + String(height) + " " + String(stride) + (bgr ? " bgr" : " rgb")
    }

    /// The framebuffer a description (`described`) is of; nil if it isn't one.
    public init?(described text: String) {
        var line: [UInt8] = []
        for b in text.utf8 { if b == 0x0a { break }; line.append(b) }
        let w = Framebuffer.words(String(decoding: line, as: UTF8.self))
        guard w.count == 7, Framebuffer.same(w[0], "framebuffer"), let base = UInt64(w[1], radix: 16), let size = UInt64(w[2], radix: 16),
              let width = UInt64(w[3]), let height = UInt64(w[4]), let stride = UInt64(w[5]) else { return nil }
        self.init(base: base, size: size, width: width, height: height, stride: stride, bgr: Framebuffer.same(w[6], "bgr"))
    }

    /// The boot framebuffer the bus manager handed this program at its start (its `framebuffer` grant): what it is and a Window over its
    /// pages; nil if it was given none.
    public static func granted(_ started: Startup) -> GrantedFramebuffer? {
        var i = 0
        while i < started.names.count {
            if let fb = Framebuffer(described: started.names[i]), let window = started.take(HandleType.framebuffer, argument: UInt32(i)) {
                return GrantedFramebuffer(framebuffer: fb, window: window)
            }
            i += 1
        }
        return nil
    }

    /// The pages its pixels are in: the address of the first and the bytes of them all.
    public var pages: (base: UInt64, length: UInt64) {
        let first = base & ~4095
        return (first, ((base + stride * height * 4 + 4095) & ~4095) - first)
    }

    /// A window over `fb`'s pages of the lease `lease` (raw: a bus manager's), write-combining: a store waits for no store before it, and the
    /// screen holds them all once `ath_combined_flush` returns. Every window over those pages is made here, for they have one type.
    public static func window(raw lease: UInt64, _ fb: Framebuffer) throws(Status) -> Handle {
        let r = sys(Call.lease, 1, lease, fb.pages.base, fb.pages.length, WindowType.writeCombine.rawValue)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// The framebuffer's pixels mapped here through its granted window: the address of its first pixel.
    public static func map(_ fb: Framebuffer, _ window: borrowing Handle) throws(Status) -> UInt64 {
        try Windows.map(window, length: fb.pages.length) + (fb.base - fb.pages.base)
    }

    /// Whether `word` is `literal`, byte for byte (String's == would compare by Unicode's rules, and pull in their tables).
    public static func same(_ word: String, _ literal: StaticString) -> Bool {
        guard word.utf8.count == literal.utf8CodeUnitCount else { return false }
        var i = 0
        for b in word.utf8 { let c = unsafe literal.utf8Start[i]; if b != c { return false }; i += 1 }
        return true
    }

    /// A description's words, split at spaces (built in a loop: the arm64 short-String rule).
    public static func words(_ text: String) -> [String] {
        var out: [String] = [], word: [UInt8] = []
        for b in text.utf8 {
            if b == 0x20 { if !word.isEmpty { out.append(String(decoding: word, as: UTF8.self)); word = [] } } else { word.append(b) }
        }
        if !word.isEmpty { out.append(String(decoding: word, as: UTF8.self)) }
        return out
    }
}

extension Lease {
    /// Ends one Window, Line or Stream (its handle needs DESTROY): every handle to it is then `revoked`, so the interrupt or requester can be bound again.
    public static func destroy(_ object: borrowing Handle) throws(Status) { try sys(Call.lease, 15, object.raw).check() }

    public static func framebuffer(_ lease: borrowing Handle) throws(Status) -> Framebuffer { try framebuffer(raw: lease.raw) }

    /// `framebuffer` of a lease the caller holds by its raw handle (the bus manager's root).
    public static func framebuffer(raw lease: UInt64) throws(Status) -> Framebuffer {
        let r = sys(Call.lease, 8, lease, 0)
        try r.check()
        return Framebuffer(base: r.r1, size: r.r2, width: r.r3 & 0xffff, height: r.r3 >> 16 & 0xffff, stride: r.r3 >> 32 & 0xffff, bgr: r.r3 >> 48 == 2)
    }
}

extension Lease {
    /// Lets `domain` (a Domain handle with MANAGE; `Process.own` for this one) use the I/O ports `[base, base + count)` of `lease`: amd64's port
    /// space, through `ioRead8` and its kin. `unsupported` where the machine has none (arm64), `noRights` for a port the lease does not hold.
    public static func ports(_ lease: borrowing Handle, domain: UInt64, base: UInt64, count: UInt64) throws(Status) {
        try sys(Call.lease, LeaseOp.ports, lease.raw, domain, base, count).check()
    }

    /// Raises `quiescing` on `signal` when `lease` starts quiescing (its holder is asked to let go), and `clear` once it is clear; the Signal
    /// needs RAISE. A Wait_Set on the Signal hears the lease's end without polling `state`.
    public static func notify(_ lease: borrowing Handle, signal: borrowing Handle, quiescing: UInt64, clear: UInt64) throws(Status) {
        try sys(Call.lease, LeaseOp.notify, lease.raw, signal.raw, quiescing, clear).check()
    }
}

#if arch(x86_64)
@_extern(c, "ath_inb") func ath_inb(_ port: UInt64) -> UInt64
@_extern(c, "ath_outb") func ath_outb(_ port: UInt64, _ value: UInt64)
@_extern(c, "ath_inw") func ath_inw(_ port: UInt64) -> UInt64
@_extern(c, "ath_outw") func ath_outw(_ port: UInt64, _ value: UInt64)
@_extern(c, "ath_inl") func ath_inl(_ port: UInt64) -> UInt64
@_extern(c, "ath_outl") func ath_outl(_ port: UInt64, _ value: UInt64)

/// Port I/O on amd64, on ports a lease gave this domain (`Lease.ports`); any other port is a fault, sent to the domain's fault endpoint.
public func ioRead8(_ port: UInt64) -> UInt8 { UInt8(truncatingIfNeeded: ath_inb(port)) }
public func ioWrite8(_ port: UInt64, _ value: UInt8) { ath_outb(port, UInt64(value)) }
public func ioRead16(_ port: UInt64) -> UInt16 { UInt16(truncatingIfNeeded: ath_inw(port)) }
public func ioWrite16(_ port: UInt64, _ value: UInt16) { ath_outw(port, UInt64(value)) }
public func ioRead32(_ port: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: ath_inl(port)) }
public func ioWrite32(_ port: UInt64, _ value: UInt32) { ath_outl(port, UInt64(value)) }
#endif
