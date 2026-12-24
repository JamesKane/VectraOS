// SPDX-License-Identifier: BSD-3-Clause

// How a program starts: its parent writes a startup block (arguments, environment, names and a table of the handles it gave the
// program), maps it read-only into the new domain and passes its address as the program's one argument. The kernel never reads it.
//
// Little-endian; offsets from the block's start.
//     0 u32 magic "ATHS"   4 u32 version (1)   8 u32 total bytes   12 u32 handle count   16 u32 handles offset (48)
//     20 u32 args count    24 u32 args offset   28 u32 env count    32 u32 env offset
//     36 u32 names count   40 u32 names offset  44 u32 directory
// A handle entry is 16 bytes: u32 info (type in the low 16 bits, an argument in the high 16), u32 0, u64 the handle's value in the new
// domain's table. Args, env and names are NUL-terminated UTF-8 strings back to back; args[0] is the program's name.
// The directory is the program's current directory at its start, an absolute path: 1 + its index in the names, or 0 for `/`.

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
    /// What the program tells the launcher of the programs it starts on (Programs.swift).
    public static let launcher: UInt32 = 19
    /// The region the program's trace points write (system/trace), from what traces it.
    public static let traceRegion: UInt32 = 20
    /// What sets the machine's clock (`Clock.setUTC`), for a service whose manifest says `clock`.
    public static let clock: UInt32 = 21
    public static func info(_ type: UInt32, _ argument: UInt32 = 0) -> UInt32 { type & 0xffff | argument << 16 }
}

/// A parent's side: collects what the program gets, then writes the block into the program's domain.
public struct StartupBuilder {
    public var args: [String] = []
    public var environment: [String] = []
    public var names: [String] = []
    /// The directory the program starts in, an absolute path: this program's own unless set; `/` for anything else. Only a
    /// name: nothing checks that it is there.
    public var directory: String
    var infos: [UInt32] = []
    var raws: [UInt64] = []

    public init() { directory = Process.directory }

    /// Adds a handle that is already in the new domain's table (`cap_copy(..., domain)` returned `raw`).
    public mutating func add(_ type: UInt32, argument: UInt32 = 0, raw: UInt64) {
        infos.append(HandleType.info(type, argument)); raws.append(raw)
    }

    /// Whether a handle of `type` has been added.
    public func has(_ type: UInt32) -> Bool {
        for i in infos where i & 0xffff == type { return true }
        return false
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
        // Last of the names, whose indices handles' arguments hold already.
        var listed = names
        let away = directory.utf8.count > 1 && directory.utf8.first == UInt8(ascii: "/")
        if away { listed.append(directory) }
        let a = strings(args), e = strings(environment), n = strings(listed)
        put32(0, 0x5348_5441); put32(4, 1); put32(8, UInt32(out.count)); put32(12, UInt32(infos.count)); put32(16, 48)
        put32(20, UInt32(args.count)); put32(24, UInt32(a)); put32(28, UInt32(environment.count)); put32(32, UInt32(e))
        put32(36, UInt32(listed.count)); put32(40, UInt32(n)); put32(44, away ? UInt32(listed.count) : 0)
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

/// A child's exit string, Plan 9's exits (D72): a page given in its startup
/// (`HandleType.status`), which the child's td_exits writes as it ends,
/// NUL-terminated, and a note it dies of too; the parent reads it once the
/// child has ended.
public struct ExitString: ~Copyable {
    /// Its longest, with its NUL (Plan 9's ERRMAX).
    public static var max: Int { 128 }
    let page: Handle

    /// A page for `child`, which `block` starts.
    public init(for child: Spawned, in block: inout StartupBuilder) throws(Status) {
        let page = try Memory.create(pages: 1)
        block.add(HandleType.status, raw: try child.give(page.raw, rights: (Rights.mapRead | Rights.mapWrite).bits))
        self.page = page
    }

    /// What the child said: "" if it said nothing (or isn't done).
    public func read() -> String {
        guard let at = try? Memory.map(page, length: 4096, Prot.read) else { return "" }
        defer { try? Memory.unmap(at, length: 4096) }
        var bytes: [UInt8] = []
        while bytes.count < Self.max {
            let b = UInt8(truncatingIfNeeded: load8(at + UInt64(bytes.count)))
            if b == 0 { break }
            bytes.append(b)
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// What this program was started with: its arguments, environment and
/// names, and the handles its parent gave it: `Startup.current`. On the
/// floor (system/sys/floor) that is the floor's, which read the block
/// before `main`; its handles stay in the floor's table until taken here or
/// through td_floor.h, never twice. A program without the floor calls
/// `Startup.run` first.
public final class Startup: @unchecked Sendable {
    public var args: [String] = []
    public var environment: [String] = []
    /// The names table, its directory among them if that isn't `/`.
    public var names: [String] = []
    /// The directory it was started in (`Process.directory` is where it is now).
    public var directory = "/"
    var entries: [UInt32] = []
    var raws: [UInt64] = []
    /// The floor's table of handles is this one's too.
    var inherits = false

    public init() {}

    /// Moves `handle` in, to go with `info`.
    public func add(_ handle: consuming Handle, info: UInt32) { entries.append(info); raws.append(handle.release()) }

    nonisolated(unsafe) static var read: Startup? = nil
    nonisolated(unsafe) static var readLock: UInt32 = 0
    /// What the program was started with; empty in one without the floor
    /// before its `run`.
    public static var current: Startup {
        let word = address(of: &readLock)
        lock(word)
        defer { unlock(word) }
        if let s = read { return s }
        let s = inheritedStartup()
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
        guard inherits else { return nil }
        let raw = inheritedTake(info)
        return raw == 0 ? nil : Handle(raw: raw)
    }

    /// The handle of `type` with `argument`, taken.
    public func take(_ type: UInt32, argument: UInt32) -> Handle? { take(HandleType.info(type, argument)) }

    /// The info words of the handles not yet taken, in order.
    public var infos: [UInt32] {
        var out: [UInt32] = inherits ? inheritedInfos() : []
        var i = 0
        while i < entries.count { if raws[i] != 0 { out.append(entries[i]) }; i += 1 }
        return out
    }
}
