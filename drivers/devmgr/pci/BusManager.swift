// SPDX-License-Identifier: BSD-3-Clause

// [BM] The bus manager's half of PCI (pci(3)): the one holder of the root lease walks the bus once, and hands each program only what its
// devices need, at the program's start: for each function a Window over its 4 KiB of configuration space and one over each memory BAR, its
// Stream, and its Line (a message line written into the device, else its wired interrupt), all minted from a lease of the program's own,
// derived from the root with one vector a function. The Streams have a lease apart, for they outlive the rest: a grant ends in two steps, on
// both buses. First its windows and lines (`endWindows`), destroyed and unmapped wherever they are mapped (design 05 §4), so that nothing of
// the driver's reaches the device. Then, once the device has stopped (a PCI function: `stop`, FunctionStop.swift; a platform device: devmgr's
// resets), its Streams and with them every pin on a Memory (`endStream`). The driver's half is the driver host's `DeviceResources` (drivers/host), which reads the description written here (`GrantedFunction`).
import DriverHost
import Sys

/// Which functions a program is handed: `VVVV:DDDD` (vendor and device, hex) or `class=CCSSPP` (class, subclass, interface, hex).
public struct DeviceMatch {
    public var vendor: UInt16 = 0, device: UInt16 = 0
    public var classCode: UInt32? = nil

    public static func parse(_ word: String) -> DeviceMatch? {
        let b = Array(word.utf8)
        if b.count == 12, b[0] == 0x63, b[5] == 0x3d {                                      // "class=" and six digits
            guard let c = UInt32(String(decoding: b[6...], as: UTF8.self), radix: 16) else { return nil }
            return DeviceMatch(classCode: c)
        }
        guard b.count == 9, b[4] == 0x3a, let v = UInt16(String(decoding: b[0..<4], as: UTF8.self), radix: 16),
              let d = UInt16(String(decoding: b[5...], as: UTF8.self), radix: 16) else { return nil }
        return DeviceMatch(vendor: v, device: d)
    }

    public func matches(_ f: PCIFunction) -> Bool {
        if let classCode { return f.classCode == classCode }
        return f.vendor == vendor && f.device == device
    }
}

/// What one program was handed: the lease of its windows and lines, its Streams' (0: it has none), both the bus manager's handles, and its
/// functions (none: a platform device).
public struct DeviceGrant {
    public var lease: UInt64 = 0
    public var stream: UInt64 = 0
    public var functions: [PCIFunction] = []
    public var framebuffer = false
    public init() {}
}

/// The Stream a platform device is given: none, one that reaches all of memory, or one that reaches the `size` bytes at physical `base`, which
/// the device has at `busBase`.
public enum PlatformStream { case none, all, window(base: UInt64, size: UInt64, busBase: UInt64) }

public final class BusManager {
    /// The root lease (raw, held for the manager's life).
    public let root: UInt64
    /// The bus, read through the root lease; nil where the firmware describes no ECAM.
    public let pci: PCIBus?

    /// A pin's interrupt: the controller's input, and how it is signalled.
    public typealias Route = (PCIFunction) -> (number: UInt64, level: Bool, activeLow: Bool)?

    public init(root: consuming RootLease) {
        let rsdp = root.rsdp
        self.root = root.handle.release()
        pci = try? PCIBus(leaseRaw: self.root, owns: false, rsdp: rsdp)
    }

    /// Hands the program in `domain` the functions any of `matches` names (devices, not bridges), and the boot framebuffer if asked, into its
    /// startup block. Its lease is derived from the root with one vector a function. Call it after the block's mounts (their arguments
    /// count `names` from 0).
    public func grant(_ matches: [DeviceMatch], framebuffer: Bool, to domain: UInt64, into block: inout StartupBuilder) throws(Status) -> DeviceGrant {
        var found: [PCIFunction] = []
        if let pci { for f in pci.functions where f.header == 0 { for m in matches where m.matches(f) { found.append(f); break } } }
        return try grant(functions: found, framebuffer: framebuffer, to: domain, into: &block)
    }

    /// Hands it exactly `functions`. `route`, asked for a function that gets no message line, is where its interrupt pin leads as the
    /// firmware says (ACPI's _PRT); nil: as `PCIBus.interrupt` has it. `dmaBits`: how wide the addresses are their DMA can name; their Streams
    /// reach no memory above that.
    public func grant(functions: [PCIFunction], framebuffer: Bool = false, route: Route = { _ in nil }, dmaBits: UInt32 = 64, to domain: UInt64,
                      into block: inout StartupBuilder) throws(Status) -> DeviceGrant {
        var g = DeviceGrant()
        g.functions = functions
        let child = sys(Call.lease, 17, root, UInt64(g.functions.count), 0, 0)              // over the root's whole range: its windows are named below
        try child.check()
        g.lease = child.r1
        do throws(Status) {
            var wired: [UInt64] = []
            if !g.functions.isEmpty {
                let streams = sys(Call.lease, 17, root, 0, 0, 0)
                try streams.check()
                g.stream = streams.r1
            }
            for f in g.functions { try give(f, wired: &wired, g.lease, streams: g.stream, route, dmaBits, to: domain, into: &block) }
            if framebuffer, let fb = try? Lease.framebuffer(raw: root) {
                let window = try Framebuffer.window(raw: g.lease, fb)
                block.add(HandleType.framebuffer, argument: UInt32(block.names.count),
                          raw: try Self.give(window.release(), Rights.inspect | Rights.mapRead | Rights.mapWrite, to: domain))
                block.names.append(fb.described)
                g.framebuffer = true
            }
        } catch { endUnused(&g); throw error }
        return g
    }

    /// One function: its windows, stream and line, given to `domain`, and its description in `names`.
    func give(_ f: PCIFunction, wired: inout [UInt64], _ lease: UInt64, streams: UInt64, _ route: Route, _ dmaBits: UInt32, to domain: UInt64, into block: inout StartupBuilder) throws(Status) {
        guard let pci else { throw .invalid }
        let at = block.names.count
        guard at < 8192 else { throw .limit }
        let windowRights = Rights.inspect | Rights.mapRead | Rights.mapWrite
        let config = sys(Call.lease, 1, lease, f.physical, 4096)
        try config.check()
        f.write(4, width: 2, f.read(4, width: 2) | 2)                                      // memory space on; bus mastering is its driver's to turn on
        block.add(HandleType.pciConfig, argument: UInt32(at), raw: try Self.give(config.r1, windowRights, to: domain))
        var described = GrantedFunction(requester: f.messageRequester, vendor: f.vendor, device: f.device, classCode: f.classCode)
        var index = 0
        while index < 6 {
            let low = f.read(0x10 + index * 4, width: 4)
            let (base, size) = pci.bar(f, index)
            if base != 0, size != 0 {
                let first = base & ~4095
                let w = sys(Call.lease, 1, lease, first, (base + size + 4095) & ~4095 - first)
                try w.check()
                // The driver's to divide (`Windows.divide`): a part of it with another memory type, or for a client to map.
                block.add(HandleType.pciBar, argument: UInt32(at << 3 | index), raw: try Self.give(w.r1, windowRights | Rights.grant | Rights.destroy, to: domain))
                described.bars.append(GrantedFunction.Window(bar: index, base: base, size: size))
            }
            index += low & 7 == 4 ? 2 : 1                                                  // a 64-bit BAR takes two registers
        }
        let stream = sys(Call.lease, 5, streams, f.requester)
        try stream.check()
        if dmaBits < 52 {                                                                  // the kernel's pages have no wider address
            let narrowed = sys(Call.lease, LeaseOp.reach, stream.r1, 0, 1 << UInt64(dmaBits), 0)
            guard narrowed.status == 0 else { close(raw: stream.r1); throw Status(raw: narrowed.status) }
        }
        block.add(HandleType.pciStream, argument: UInt32(at), raw: try Self.give(stream.r1, Rights.inspect | Rights.manage, to: domain))
        let lineRights = Rights.grant | Rights.inspect | Rights.destroy | Rights.wait                 // GRANT: the driver host copies it, for a thread that waits on it
        if let made = try pci.messageLine(f, vectors: 1, lease: lease) {
            described.interrupt = .message(msix: pci.capability(f, 0x11) != nil, vectors: made.vectors.count, core: made.vectors[0].core)
            let raw = made.line.release()
            block.add(HandleType.pciLine, argument: UInt32(at), raw: try Self.give(raw, lineRights, to: domain))
        } else {
            let refusal = pci.messageRefusal?.rawValue ?? 0
            let i = route(f) ?? pci.interrupt(f)
            described.interrupt = .wired(number: i.number, refusal: refusal)
            if !wired.contains(i.number) {                                                 // one Line to an interrupt: its functions share it
                wired.append(i.number)
                let made = sys(Call.lease, 2, lease, i.number, (i.level ? 1 : 0) | (i.activeLow ? 2 : 0))
                if made.status == 0 { block.add(HandleType.pciLine, argument: UInt32(at), raw: try Self.give(made.r1, lineRights, to: domain)) }
            }
        }
        block.names.append(described.text)
    }

    /// Hands the program in `domain` a platform device: a Window over the pages of each of `described`'s BARs, a Line on each of `lines`, its
    /// interrupts, and, if `reach` says so, its Stream. The windows and lines end with one lease and the Stream with another, so that what the
    /// Stream has attached can outlive them (`endStream`). `id`: the device's in the IORT, 0 where it names none.
    public func grant(platform described: GrantedFunction, lines: [(number: UInt64, level: Bool, activeLow: Bool)], reach: PlatformStream, id: UInt64 = 0,
                      to domain: UInt64, into block: inout StartupBuilder) throws(Status) -> DeviceGrant {
        let at = block.names.count
        guard at < 8192, lines.count <= 8 else { throw .limit }
        var g = DeviceGrant()
        let registers = sys(Call.lease, 17, root, UInt64(lines.count), 0, 0)
        try registers.check()
        g.lease = registers.r1
        do throws(Status) {
            for b in described.bars {
                let first = b.base & ~4095
                let w = sys(Call.lease, 1, g.lease, first, (b.base + b.size + 4095) & ~4095 - first)
                try w.check()
                block.add(HandleType.pciBar, argument: UInt32(at << 3 | b.bar),
                          raw: try Self.give(w.r1, Rights.inspect | Rights.mapRead | Rights.mapWrite | Rights.grant | Rights.destroy, to: domain))
            }
            var k = 0
            while k < lines.count {
                let l = lines[k]
                let made = sys(Call.lease, 2, g.lease, l.number, (l.level ? 1 : 0) | (l.activeLow ? 2 : 0))
                try made.check()
                block.add(HandleType.pciLine, argument: UInt32(at | k << 13),
                          raw: try Self.give(made.r1, Rights.grant | Rights.inspect | Rights.destroy | Rights.wait, to: domain))
                k += 1
            }
            var wanted = true
            if case .none = reach { wanted = false }
            if wanted {
                let child = sys(Call.lease, 17, root, 0, 0, 0)
                try child.check()
                g.stream = child.r1
                let stream = sys(Call.lease, 5, g.stream, id)
                try stream.check()
                if case .window(let base, let size, let busBase) = reach {
                    let narrowed = sys(Call.lease, LeaseOp.reach, stream.r1, base, size, busBase)
                    guard narrowed.status == 0 else { close(raw: stream.r1); throw Status(raw: narrowed.status) }
                }
                block.add(HandleType.pciStream, argument: UInt32(at), raw: try Self.give(stream.r1, Rights.inspect | Rights.manage, to: domain))
            }
        } catch { endUnused(&g); throw error }
        block.names.append(described.text)
        return g
    }

    /// Ends a grant's windows and lines: whatever of its driver is still running touches the device no more. Whether they are all gone.
    @discardableResult
    public func endWindows(_ g: inout DeviceGrant) -> Bool {
        guard g.lease != 0 else { return true }
        defer { g.lease = 0 }
        return sever(g.lease)
    }
    /// Stops a PCI grant's functions, its windows ended: whether every one was reset, so that nothing the driver asked of it is left. One that
    /// can't be is silent, and its Stream to be kept until its next driver has reset it.
    /// `said`: what each says was pending.
    public func stop(_ g: DeviceGrant) -> (reset: Bool, said: String) {
        var reset = true, said = ""
        for f in g.functions {
            let s = FunctionStop.stop(f, now: { Clock.monotonic() }, sleep: Self.sleep)
            if s.state != .reset { reset = false }
            said += "; " + s.pending.text
        }
        return (reset, said)
    }
    /// Only turns off their messages and bus mastering: nothing had been asked of them, or `quiesce` is to come.
    public func silence(_ g: DeviceGrant) { for f in g.functions { FunctionStop.silence(f) } }

    static func sleep(_ ms: Int) { Sys.sleep(until: Clock.monotonic() + Int64(ms) * 1_000_000) }

    /// Ends a grant no program ran with.
    private func endUnused(_ g: inout DeviceGrant) {
        endWindows(&g)
        silence(g)
        if g.stream != 0 { endStream(g.stream); g.stream = 0 }
    }

    /// Ends Streams by their lease, and with them every pin on a Memory: only once their device neither writes nor reads.
    @discardableResult
    public func endStream(_ lease: UInt64) -> Bool { sever(lease) }

    private func sever(_ lease: UInt64) -> Bool {
        _ = sys(Call.lease, 9, lease, 1)
        let clear = sys(Call.lease, 11, lease).r1 == 2
        _ = sys(Call.capClose, lease)
        return clear
    }

    /// A copy of `raw` in `domain` with `rights`; this domain's handle is closed (the object lives on, its maker's, until its lease is severed).
    static func give(_ raw: UInt64, _ rights: Rights, to domain: UInt64) throws(Status) -> UInt64 {
        let r = sys(Call.capCopy, raw, rights.bits, domain)
        _ = sys(Call.capClose, raw)
        try r.check()
        return r.r1
    }

    /// Ends a PCI grant whose program has ended, for a manager that doesn't start its driver again and so never hears that the device was quieted:
    /// if a function couldn't be reset, its Stream's lease stays, and what the program left attached with it. Whether the rest is clear.
    @discardableResult
    public func end(_ grant: DeviceGrant) -> Bool {
        var g = grant
        let clear = endWindows(&g)
        guard stop(g).reset, g.stream != 0 else { return clear }
        return endStream(g.stream) && clear
    }

    /// Before another kernel takes the memory: every device silent, all at once, then what each has under way waited for, half a second for all
    /// that don't say they are done. A bridge stays as it is, for what the next boot starts.
    public func quiesce() {
        guard let pci else { return }
        for f in pci.functions where f.header == 0 { FunctionStop.silence(f, interrupts: false) }
        var left = 2 * FunctionStop.patience
        for f in pci.functions where f.header == 0 {
            _ = FunctionStop.stop(f, resetting: false, patience: min(left, FunctionStop.patience), now: { Clock.monotonic() }) { left -= $0; Self.sleep($0) }
        }
    }
}
