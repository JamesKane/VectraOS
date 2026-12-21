// [BM] The bus manager's half of PCI (pci(3)): the one holder of the root lease walks the bus once, and hands each program only what its
// devices need, at the program's start: for each function a Window over its 4 KiB of configuration space and one over each memory BAR, its
// Stream, and its Line (a message line written into the device, else its wired interrupt), all minted from a lease of the program's own,
// derived from the root with one vector a function. Ending the grant turns the functions' bus mastering and messages off and severs that
// lease, which destroys every window, line and stream made from it and unmaps them wherever they are mapped (design 05 §4). The driver's
// half is `PCIBus(granted:)`: the functions handed over, and nothing to name another device with.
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

/// What one program was handed: its lease (the bus manager's handle) and its functions.
public struct DeviceGrant {
    public var lease: UInt64 = 0
    public var functions: [PCIFunction] = []
    public var framebuffer = false
}

/// What the driver's bus holds for one granted function (raw handles, 0 once taken).
struct GrantedFunction {
    enum Kind { case none, wired, msi, msix }
    var requester: UInt64                                       // segment << 16 | bus << 8 | device << 3 | function
    var kind: Kind
    var vectors: Int, core: UInt64, number: UInt64, refusal: UInt32
    var line: UInt64, stream: UInt64
    var config: UInt64 = 0                                      // the configuration window (mapped; kept for `confined`)
    var bars: [(index: Int, base: UInt64, size: UInt64, window: UInt64, at: UInt64)]
}

public final class BusManager {
    /// The root lease (raw, held for the manager's life).
    public let root: UInt64
    /// The bus, read through the root lease; nil where the firmware describes no ECAM.
    public let pci: PCIBus?

    public init(root: consuming Handle) {
        self.root = root.release()
        pci = try? PCIBus(leaseRaw: self.root, owns: false)
    }

    /// Hands the program in `domain` the functions any of `matches` names (devices, not bridges), and the boot framebuffer if asked, into its
    /// startup block. Its lease is derived from the root with one vector a function. Call it after the block's mounts (their arguments
    /// count `names` from 0).
    public func grant(_ matches: [DeviceMatch], framebuffer: Bool, to domain: UInt64, into block: inout StartupBuilder) throws(Status) -> DeviceGrant {
        var g = DeviceGrant()
        if let pci { for f in pci.functions where f.header == 0 { for m in matches where m.matches(f) { g.functions.append(f); break } } }
        let child = sys(Call.lease, 17, root, UInt64(g.functions.count), 0, 0)              // over the root's whole range: its windows are named below
        try child.check()
        g.lease = child.r1
        do throws(Status) {
            var wired: [UInt64] = []
            for f in g.functions { try give(f, wired: &wired, g.lease, to: domain, into: &block) }
            if framebuffer, let fb = try? Lease.framebuffer(raw: root) {
                let base = fb.base & ~4095
                let length = ((fb.base + fb.stride * fb.height * 4 + 4095) & ~4095) - base
                let w = sys(Call.lease, 1, g.lease, base, length)
                try w.check()
                block.add(HandleType.framebuffer, argument: UInt32(block.names.count),
                          raw: try Self.give(w.r1, Rights.inspect | Rights.mapRead | Rights.mapWrite, to: domain))
                block.names.append(fb.described)
                g.framebuffer = true
            }
        } catch { end(g); throw error }
        return g
    }

    /// One function: its windows, stream and line, given to `domain`, and its description in `names`.
    func give(_ f: PCIFunction, wired: inout [UInt64], _ lease: UInt64, to domain: UInt64, into block: inout StartupBuilder) throws(Status) {
        guard let pci else { throw .invalid }
        let at = block.names.count
        guard at < 8192 else { throw .limit }
        let windowRights = Rights.inspect | Rights.mapRead | Rights.mapWrite
        let config = sys(Call.lease, 1, lease, f.physical, 4096)
        try config.check()
        block.add(HandleType.pciConfig, argument: UInt32(at), raw: try Self.give(config.r1, windowRights, to: domain))
        var description = "pci " + String(f.messageRequester, radix: 16)
        var index = 0
        while index < 6 {
            let low = f.read(0x10 + index * 4, width: 4)
            let (base, size) = pci.bar(f, index)
            if base != 0, size != 0 {
                let first = base & ~4095
                let w = sys(Call.lease, 1, lease, first, (base + size + 4095) & ~4095 - first)
                try w.check()
                block.add(HandleType.pciBar, argument: UInt32(at << 3 | index), raw: try Self.give(w.r1, windowRights, to: domain))
                description += " bar " + String(index) + " " + String(base, radix: 16) + " " + String(size, radix: 16)
            }
            index += low & 7 == 4 ? 2 : 1                                                  // a 64-bit BAR takes two registers
        }
        let stream = sys(Call.lease, 5, lease, f.requester)
        try stream.check()
        block.add(HandleType.pciStream, argument: UInt32(at), raw: try Self.give(stream.r1, Rights.inspect | Rights.manage, to: domain))
        let lineRights = Rights.inspect | Rights.destroy | Rights.wait
        if let made = try pci.messageLine(f, vectors: 1, lease: lease) {
            description += (pci.capability(f, 0x11) != nil ? " msix " : " msi ") + String(made.vectors.count) + " " + String(made.vectors[0].core)
            let raw = made.line.release()
            block.add(HandleType.pciLine, argument: UInt32(at), raw: try Self.give(raw, lineRights, to: domain))
        } else {
            let refusal = pci.messageRefusal?.rawValue ?? 0
            let i = pci.interrupt(f)
            description += " wired " + String(i.number) + " " + String(refusal)
            if !wired.contains(i.number) {                                                 // one Line to an interrupt: its functions share it
                wired.append(i.number)
                let made = sys(Call.lease, 2, lease, i.number, (i.level ? 1 : 0) | (i.activeLow ? 2 : 0))
                if made.status == 0 { block.add(HandleType.pciLine, argument: UInt32(at), raw: try Self.give(made.r1, lineRights, to: domain)) }
            }
        }
        block.names.append(description)
    }

    /// A copy of `raw` in `domain` with `rights`; this domain's handle is closed (the object lives on, its maker's, until its lease is severed).
    static func give(_ raw: UInt64, _ rights: Rights, to domain: UInt64) throws(Status) -> UInt64 {
        let r = sys(Call.capCopy, raw, rights.bits, domain)
        _ = sys(Call.capClose, raw)
        try r.check()
        return r.r1
    }

    /// Ends a grant (its program has ended, or is ending): each function's bus mastering and message interrupts off and INTx masked, so it
    /// reaches no memory and raises nothing, then its lease severed (END with GONE). Whether the lease is clear now.
    @discardableResult
    public func end(_ g: DeviceGrant) -> Bool {
        if let pci {
            for f in g.functions {
                if let at = pci.capability(f, 0x11) { f.write(at + 2, width: 2, f.read(at + 2, width: 2) & ~0xc000) }
                if let at = pci.capability(f, 0x05) { f.write(at + 2, width: 2, f.read(at + 2, width: 2) & ~1) }
                f.write(4, width: 2, (f.read(4, width: 2) & ~4) | 0x400)
            }
        }
        guard g.lease != 0 else { return true }
        _ = sys(Call.lease, 9, g.lease, 1)
        let clear = sys(Call.lease, 11, g.lease).r1 == 2
        _ = sys(Call.capClose, g.lease)
        return clear
    }
}

extension PCIBus {
    /// Whether a driver's bus reaches nothing past what was handed over for `f`: the root lease is refused this program, its configuration
    /// window is no lease to mint a window from, and it maps no page past its own 4 KiB, nor any BAR's window past the BAR's pages.
    public func confined(_ f: PCIFunction) -> Bool {
        guard lease == 0, let g = grant(f), grants[g].config != 0 else { return false }
        guard sys(Call.lease, 0).status == UInt64(Status.noRights.rawValue) else { return false }
        guard sys(Call.lease, 1, grants[g].config, f.physical, 4096).status != 0 else { return false }
        guard sys(Call.vmMap, Process.own, grants[g].config, 4096, 4096, 0, Prot.read).status != 0 else { return false }
        for b in grants[g].bars {
            let pages = ((b.base + b.size + 4095) & ~4095) - (b.base & ~4095)
            guard sys(Call.vmMap, Process.own, b.window, pages, 4096, 0, Prot.read).status != 0 else { return false }
        }
        return true
    }

    /// A driver's bus: the functions the bus manager handed this program at its start (`BusManager.grant`), each read through its own
    /// configuration window; no root lease, and nothing to name another device with. Empty if it was handed none.
    public convenience init(granted started: inout Started) throws(Status) {
        try self.init(grantedFrom: &started)
    }
}

extension PCIBus {
    /// The handles and descriptions of a grant, taken from the startup block.
    convenience init(grantedFrom started: inout Started) throws(Status) {
        self.init(empty: ())
        var i = 0
        while i < started.names.count {
            let w = Framebuffer.words(started.names[i])
            if w.count >= 6, Framebuffer.same(w[0], "pci"), let requester = UInt64(w[1], radix: 16), let config = started.take(HandleType.pciConfig, argument: UInt32(i)) {
                let at = try Windows.map(config, length: 4096)
                var g = GrantedFunction(requester: requester, kind: .none, vectors: 0, core: 0, number: 0, refusal: 0, line: 0, stream: 0, bars: [])
                g.config = config.release()                                                // mapped for the program's life
                var k = 2
                while k < w.count {
                    if Framebuffer.same(w[k], "bar"), k + 3 < w.count, let n = Int(w[k + 1]), let base = UInt64(w[k + 2], radix: 16), let size = UInt64(w[k + 3], radix: 16),
                       let window = started.take(HandleType.pciBar, argument: UInt32(i << 3 | n)) {
                        g.bars.append((n, base, size, window.release(), 0)); k += 4
                    } else if Framebuffer.same(w[k], "msix") || Framebuffer.same(w[k], "msi"), k + 2 < w.count {
                        g.kind = Framebuffer.same(w[k], "msix") ? .msix : .msi; g.vectors = Int(w[k + 1]) ?? 1; g.core = UInt64(w[k + 2]) ?? 0; k += 3
                    } else if Framebuffer.same(w[k], "wired"), k + 2 < w.count {
                        g.kind = .wired; g.number = UInt64(w[k + 1]) ?? 0; g.refusal = UInt32(w[k + 2]) ?? 0; k += 3
                    } else { k += 1 }
                }
                g.line = started.take(HandleType.pciLine, argument: UInt32(i))?.release() ?? 0
                g.stream = started.take(HandleType.pciStream, argument: UInt32(i))?.release() ?? 0
                let id = mmioRead(at, width: 4)
                functions.append(PCIFunction(segment: requester >> 16, bus: requester >> 8 & 0xff, slot: requester >> 3 & 0x1f, function: requester & 7,
                                             config: at, vendor: UInt16(id & 0xffff), device: UInt16(id >> 16),
                                             classCode: UInt32(mmioRead(at + 8, width: 4) >> 8), header: mmioRead(at + 0xc, width: 4) >> 16 & 0x7f))
                grants.append(g)
            }
            i += 1
        }
    }
}
