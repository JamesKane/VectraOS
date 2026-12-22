// SPDX-License-Identifier: BSD-3-Clause

// How a program starts: its parent writes a startup block (arguments, environment, names and a table of the handles it gave the
// program), maps it read-only into the new domain and passes its address as the program's one argument. The kernel never reads it.
//
// Little-endian; offsets from the block's start.
//     0 u32 magic "ATHS"   4 u32 version (1)   8 u32 total bytes   12 u32 handle count   16 u32 handles offset (48)
//     20 u32 args count    24 u32 args offset   28 u32 env count    32 u32 env offset
//     36 u32 names count   40 u32 names offset  44 u32 0
// A handle entry is 16 bytes: u32 info (type in the low 16 bits, an argument in the high 16), u32 0, u64 the handle's value in the new
// domain's table. Args, env and names are NUL-terminated UTF-8 strings back to back; args[0] is the program's name.

public enum HandleType {
    public static let fd: UInt32 = 1, nsDir: UInt32 = 2, bootfs: UInt32 = 3, status: UInt32 = 4, user0: UInt32 = 5
    public static let domainSelf: UInt32 = 6, schedContext: UInt32 = 7, log: UInt32 = 8, epoch: UInt32 = 9
    /// A device the bus manager handed over (pci(3)): each with its argument the index in `names` of the device's description; a BAR's
    /// window with that index << 3 | the BAR's number.
    public static let pciConfig: UInt32 = 10, pciBar: UInt32 = 11, pciLine: UInt32 = 12, pciStream: UInt32 = 13, framebuffer: UInt32 = 14
    /// Not a handle: where the record of the libraries a program was linked with is (linkmap(6)).
    public static let linkMap: UInt32 = 15
    /// Node's: a mount's forwarder, the end to serve the program's own tree on, and the session's board.
    public static let nsReconnect: UInt32 = 16, export: UInt32 = 17, srvBoard: UInt32 = 18
    public static func info(_ type: UInt32, _ argument: UInt32 = 0) -> UInt32 { type & 0xffff | argument << 16 }
}

/// A parent's side: collects what the program gets, then writes the block into the program's domain.
public struct StartupBuilder {
    public var args: [String] = []
    public var environment: [String] = []
    public var names: [String] = []
    var infos: [UInt32] = []
    var raws: [UInt64] = []

    public init() {}

    /// Adds a handle that is already in the new domain's table (`cap_copy(..., domain)` returned `raw`).
    public mutating func add(_ type: UInt32, argument: UInt32 = 0, raw: UInt64) {
        infos.append(HandleType.info(type, argument)); raws.append(raw)
    }

    /// Adds a namespace entry: a service handle (already in the new domain) that serves Node at `path` in the program's namespace; with
    /// `create`, new files may be made at `path` itself.
    public mutating func mount(_ path: String, raw: UInt64, create: Bool = false) {
        add(HandleType.nsDir, argument: UInt32(names.count) | (create ? 1 << 14 : 0), raw: raw)
        names.append(path)
    }

    /// The block's bytes.
    public func bytes() -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 48 + 16 * infos.count)
        func put32(_ at: Int, _ v: UInt32) { var i = 0; while i < 4 { out[at + i] = UInt8(truncatingIfNeeded: v >> UInt32(8 * i)); i += 1 } }
        func put64(_ at: Int, _ v: UInt64) { var i = 0; while i < 8 { out[at + i] = UInt8(truncatingIfNeeded: v >> UInt64(8 * i)); i += 1 } }
        var h = 0
        while h < infos.count { put32(48 + 16 * h, infos[h]); put64(48 + 16 * h + 8, raws[h]); h += 1 }
        func strings(_ list: [String]) -> Int {
            let start = out.count
            for s in list { out.append(contentsOf: s.utf8); out.append(0) }
            return start
        }
        let a = strings(args), e = strings(environment), n = strings(names)
        put32(0, 0x5348_5441); put32(4, 1); put32(8, UInt32(out.count)); put32(12, UInt32(infos.count)); put32(16, 48)
        put32(20, UInt32(args.count)); put32(24, UInt32(a)); put32(28, UInt32(environment.count)); put32(32, UInt32(e))
        put32(36, UInt32(names.count)); put32(40, UInt32(n))
        return out
    }

    /// Writes the block into a Memory, maps it read-only in `child` (a Domain handle with MANAGE) and returns its address there. `me` is
    /// this program's own Domain handle, for the temporary mapping.
    public func install(into child: UInt64, from me: UInt64) throws(Status) -> UInt64 {
        let data = bytes()
        let pages = UInt64((data.count + 4095) / 4096)
        let mem = sys(Call.memCreate, pages, 1)
        try mem.check()
        let mine = sys(Call.vmMap, me, mem.r1, 0, pages << 12, 0, Prot.read | Prot.write)
        if mine.status != 0 { _ = sys(Call.capClose, mem.r1); try mine.check() }
        var i = 0
        while i < data.count { store8(mine.r1 + UInt64(i), UInt64(data[i])); i += 1 }
        _ = sys(Call.vmUnmap, me, mine.r1, pages << 12)
        let theirs = sys(Call.vmMap, child, mem.r1, 0, pages << 12, 0, Prot.read)
        _ = sys(Call.capClose, mem.r1)
        try theirs.check()
        return theirs.r1
    }
}

/// What this program was started with: its arguments, environment and
/// names, and the handles its parent gave it. `Startup.run` reads the
/// block once, at the program's start; `Startup.current` is that reading
/// from then on.
public final class Startup: @unchecked Sendable {
    public var args: [String] = []
    public var environment: [String] = []
    public var names: [String] = []
    var entries: [UInt32] = []
    var raws: [UInt64] = []

    public init() {}

    /// Moves `handle` in, to go with `info`.
    public func add(_ handle: consuming Handle, info: UInt32) { entries.append(info); raws.append(handle.release()) }

    nonisolated(unsafe) static var read: Startup? = nil
    /// The block `run` read; empty before it ran.
    public static var current: Startup {
        if let s = read { return s }
        let s = Startup()
        read = s
        return s
    }

    /// The handle given with `info` (`HandleType.info(type, argument)`; a
    /// type alone for argument 0), the caller's from then on: asking again
    /// gives nil.
    public func take(_ info: UInt32) -> Handle? {
        var i = 0
        while i < entries.count {
            if entries[i] == info, raws[i] != 0 { let raw = raws[i]; raws[i] = 0; return Handle(raw: raw) }
            i += 1
        }
        return nil
    }

    /// The handle of `type` with `argument`, taken.
    public func take(_ type: UInt32, argument: UInt32) -> Handle? { take(HandleType.info(type, argument)) }

    /// The info words of the handles not yet taken, in order.
    public var infos: [UInt32] {
        var out: [UInt32] = []
        var i = 0
        while i < entries.count { if raws[i] != 0 { out.append(entries[i]) }; i += 1 }
        return out
    }

    /// A program's first act: reads the block the parent mapped at `address`, sets `Process` from its domain and SchedContext entries.
    public static func run(at address: UInt64) throws(Status) -> Startup {
        guard ld32(address) == 0x5348_5441, ld32(address + 4) == 1 else { throw Status.invalid }
        let total = UInt64(ld32(address + 8))
        let s = Startup()
        let count = UInt64(ld32(address + 12)), table = UInt64(ld32(address + 16))
        guard table + 16 * count <= total else { throw Status.invalid }
        var i: UInt64 = 0
        while i < count {
            s.entries.append(ld32(address + table + 16 * i)); s.raws.append(load64(address + table + 16 * i + 8)); i += 1
        }
        var kept = 0
        while kept < s.entries.count {                                // the epoch and the link map are numbers, not handles
            if s.entries[kept] == HandleType.info(HandleType.epoch) { Process.epochValue = s.raws[kept]; s.raws[kept] = 0 }
            if s.entries[kept] == HandleType.info(HandleType.linkMap) { s.raws[kept] = 0 }
            kept += 1
        }
        s.args = try strings(address, total, 20, 24); s.environment = try strings(address, total, 28, 32); s.names = try strings(address, total, 36, 40)
        guard let own = s.take(HandleType.domainSelf), let sched = s.take(HandleType.schedContext) else { throw Status.invalid }
        Process.use(own: own.raw, sched: sched.raw)
        _ = own.release(); _ = sched.release()
        read = s
        return s
    }

    /// One of the block's string lists (its count and offset words at `countAt` and `offsetAt`), built in loops (the arm64 short-String rule).
    static func strings(_ address: UInt64, _ total: UInt64, _ countAt: UInt64, _ offsetAt: UInt64) throws(Status) -> [String] {
        var out: [String] = []
        var n = UInt64(ld32(address + countAt)), at = UInt64(ld32(address + offsetAt))
        while n > 0 {
            var bytes: [UInt8] = []
            while true {
                guard at < total else { throw Status.invalid }
                let b = UInt8(truncatingIfNeeded: load8(address + at)); at += 1
                if b == 0 { break }
                bytes.append(b)
            }
            out.append(String(decoding: bytes, as: UTF8.self)); n -= 1
        }
        return out
    }
}

func ld32(_ address: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: load32(address)) }

extension Startup {
    /// For a program started with one handle of its own (a service's endpoint, a client's call handle): runs the startup and returns it.
    public static func service(at address: UInt64) throws(Status) -> Handle {
        let s = try run(at: address)
        guard let h = s.take(HandleType.user0) else { throw Status.invalid }
        return h
    }
}
