// SPDX-License-Identifier: BSD-3-Clause

// Starting a program: its ELF from a bootfs image, loaded into a new domain, then a startup block (Startup.swift) and a thread.
// `Spawn.load` makes the domain and maps the image; the caller copies the handles it wants the program to have (`Spawned.give`), builds
// a block and calls `start`, which tells the launcher of it if it can (Programs.swift). The program's stack is at `stackBase`, 4 pages unless asked for more (lazily filled); its first fault, with no fault endpoint bound, ends its domain.

/// A bootfs image mapped in this domain (the Memory the kernel gave userboot, passed on).
public struct Bootfs {
    public let base: UInt64
    public let size: UInt64

    /// Maps the whole image of `memory` (read-only) through this domain's handle `me`.
    public static func map(_ memory: UInt64, me: UInt64) throws(Status) -> Bootfs {
        let head = sys(Call.vmMap, me, memory, 0, 4096, 0, Prot.read)
        try head.check()
        guard ld32(head.r1) == 0xA56D_3FF9 else { _ = sys(Call.vmUnmap, me, head.r1, 4096); throw Status.invalid }
        var end = 16 + UInt64(ld32(head.r1 + 4))
        let dirPages = (end + 4095) >> 12
        _ = sys(Call.vmUnmap, me, head.r1, 4096)
        var map = sys(Call.vmMap, me, memory, 0, dirPages << 12, 0, Prot.read)
        try map.check()
        var at: UInt64 = 16
        let directoryEnd = end
        while at + 12 <= directoryEnd {
            let nameLength = UInt64(ld32(map.r1 + at)), dataLength = UInt64(ld32(map.r1 + at + 4)), dataOffset = UInt64(ld32(map.r1 + at + 8))
            if dataOffset + dataLength > end { end = dataOffset + dataLength }
            at += (12 + nameLength + 3) & ~3
        }
        _ = sys(Call.vmUnmap, me, map.r1, dirPages << 12)
        map = sys(Call.vmMap, me, memory, 0, ((end + 4095) >> 12) << 12, 0, Prot.read)
        try map.check()
        return Bootfs(base: map.r1, size: end)
    }

    /// The file named `name` (bytes compared): its offset in the image and its length.
    public func find(_ name: String) -> (offset: UInt64, length: UInt64)? {
        guard size >= 16, ld32(base) == 0xA56D_3FF9 else { return nil }
        let end = 16 + UInt64(ld32(base + 4))
        var at: UInt64 = 16
        let wanted = Array(name.utf8)
        while at + 12 <= end {
            let nameLength = UInt64(ld32(base + at)), dataLength = UInt64(ld32(base + at + 4)), dataOffset = UInt64(ld32(base + at + 8))
            guard nameLength >= 1 else { return nil }
            if Int(nameLength) - 1 == wanted.count {
                var same = true, i = 0
                while i < wanted.count { if load8(base + at + 12 + UInt64(i)) != UInt64(wanted[i]) { same = false; break }; i += 1 }
                if same { return (dataOffset, dataLength) }
            }
            at += (12 + nameLength + 3) & ~3
        }
        return nil
    }
}

/// A program loaded into a domain of its own, not yet started.
public struct Spawned {
    public let domain: UInt64
    let entry: UInt64
    let me: UInt64
    let sched: UInt64
    /// The first thread's stack pointer, and its thread pointer (0: none).
    let stackTop: UInt64
    let tls: UInt64
    /// The record of the libraries the program was linked with, in its memory (linkmap(6)); 0 for none.
    let linkMap: UInt64
    /// The program's file, and its code and its libraries' where they run: what the launcher is told of it.
    public var path: [UInt8] = []
    public var code: [LoadedCode] = []

    public static let stackBase: UInt64 = 0x21_0000_0000

    public init(domain: UInt64, entry: UInt64, me: UInt64, sched: UInt64, stackTop: UInt64, tls: UInt64 = 0, linkMap: UInt64 = 0) {
        self.domain = domain; self.entry = entry; self.me = me; self.sched = sched
        self.stackTop = stackTop; self.tls = tls; self.linkMap = linkMap
    }

    /// Copies `handle` (this domain's) into the program's table with `rights`: its value there.
    public func give(_ handle: UInt64, rights: UInt64) throws(Status) -> UInt64 {
        let r = sys(Call.capCopy, handle, rights, domain)
        try r.check()
        return r.r1
    }

    /// Starts the program with `block` as its startup (its own Domain and the SchedContext are added). The launcher is told of it
    /// first, unless the block has a handle for that already: its faults are then crash records (crash(6)), and proc(4) lists it.
    public func start(_ block: StartupBuilder) throws(Status) {
        var block = block
        block.add(HandleType.domainSelf, raw: try give(domain, rights: Rights.kill.bits | Rights.inspect.bits | Rights.manage.bits))
        block.add(HandleType.schedContext, raw: try give(sched, rights: Rights.call.bits | Rights.grant.bits))
        if !block.has(HandleType.launcher) {
            var told = path
            if told.isEmpty, let first = block.args.first { told = ProgramCall.bytes(first) }
            if let its = ProgramCall.tell(domain, told, code), sys(Call.faultBind, domain, its.raw).status == 0 {
                block.add(HandleType.launcher, raw: try give(its.raw, rights: Rights.call.bits))
            }
        }
        if linkMap != 0 { block.add(HandleType.linkMap, raw: linkMap) }
        let at = try block.install(into: domain, from: me)
        let t = sys(Call.threadCreate, domain, sched, entry, stackTop, at, tls)
        try t.check()
        let started = sys(Call.threadStart, t.r1)
        _ = sys(Call.capClose, t.r1)
        try started.check()
    }
}

public enum Spawn {
    /// Loads the program `name` of `bootfs` into a new domain that holds `authority` (1 log, 2 mint-executable, as `domain_create`).
    public static func load(_ bootfs: Bootfs, _ name: String, me: UInt64, sched: UInt64, authority: UInt64, stackPages: UInt64 = 4) throws(Status) -> Spawned {
        guard let file = bootfs.find(name) else { throw Status.invalid }
        var made = try load(elfAt: bootfs.base + file.offset, me: me, sched: sched, authority: authority, stackPages: stackPages)
        made.path = ProgramCall.bytes(name)
        var i = 0
        while i < made.code.count { made.code[i].path = made.path; i += 1 }
        return made
    }

    /// Loads the ELF program that is in this domain's memory at `elf` (a bootfs file, or a file read from a volume) into a new domain.
    public static func load(elfAt elf: UInt64, me: UInt64, sched: UInt64, authority: UInt64, stackPages: UInt64 = 4) throws(Status) -> Spawned {
        guard ld32(elf) == 0x464c_457f, load8(elf + 4) == 2 else { throw Status.invalid }
        let entry = load64(elf + 0x18), phoff = load64(elf + 0x20), phnum = load8(elf + 0x38) | load8(elf + 0x39) << 8
        let d = sys(Call.domainCreate, authority)
        try d.check()
        var code: [LoadedCode] = []
        do throws(Status) {
            var p: UInt64 = 0
            while p < phnum {
                let ph = elf + phoff + p * 56
                p += 1
                if ld32(ph) != 1 { continue }                                         // PT_LOAD
                let flags = ld32(ph + 4), offset = load64(ph + 8), vaddr = load64(ph + 16), filesz = load64(ph + 32), memsz = load64(ph + 40)
                let lead = vaddr & 4095, pages = (lead + memsz + 4095) >> 12, length = pages << 12
                let wantsExec = flags & 1 != 0
                if wantsExec { code.append(LoadedCode(base: vaddr, size: memsz, offset: offset, path: [])) }
                let prot = (flags & 4 != 0 ? Prot.read : 0) | (flags & 2 != 0 ? Prot.write : 0) | (wantsExec ? Prot.exec : 0)
                let mem = sys(Call.memCreate, pages, wantsExec ? 3 : 1)
                try mem.check()
                let mine = sys(Call.vmMap, me, mem.r1, 0, length, 0, Prot.read | Prot.write)
                try mine.check()
                var i: UInt64 = 0
                while i < filesz { store8(mine.r1 + lead + i, load8(elf + offset + i)); i += 1 }
                _ = sys(Call.vmUnmap, me, mine.r1, length)
                let theirs = sys(Call.vmMap, d.r1, mem.r1, 0, length, vaddr & ~4095, prot)
                _ = sys(Call.capClose, mem.r1)
                try theirs.check()
            }
            let stack = sys(Call.memCreate, stackPages, 0)
            try stack.check()
            let mapped = sys(Call.vmMap, d.r1, stack.r1, 0, stackPages * 4096, Spawned.stackBase, Prot.read | Prot.write)
            _ = sys(Call.capClose, stack.r1)
            try mapped.check()
        } catch {                                                                  // a domain with no thread ends only if it is ended
            _ = sys(Call.domainKill, d.r1, 0)
            _ = sys(Call.capClose, d.r1)
            throw error
        }
        var made = Spawned(domain: d.r1, entry: entry, me: me, sched: sched, stackTop: Spawned.stackBase + stackPages * 4096)
        made.code = code
        return made
    }
}

nonisolated(unsafe) var exitEvents: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)

extension Spawned {
    /// Waits until the program's domain has ended and returns its exit code (a Wait_Set on the Domain; one thread at a time).
    public func exitCode() -> UInt64 {
        let set = sys(Call.waitsetCreate)
        if set.status != 0 { return 0xdead }
        defer { _ = sys(Call.capClose, set.r1) }
        if sys(Call.waitsetWatch, set.r1, domain, 1, domain).status != 0 { return 0xdead }
        while true {
            let info = sys(Call.domainInfo, domain)
            if info.status == 0, info.r1 == 2 { return info.r2 }
            _ = sys(Call.waitsetWait, set.r1, address(of: &exitEvents), 1, 0)
        }
    }
}

extension Bootfs {
    /// The names of the files whose names start with `prefix`, with each one's offset and length in the image.
    public func files(prefix: String) -> [(name: String, offset: UInt64, length: UInt64)] {
        guard size >= 16, ld32(base) == 0xA56D_3FF9 else { return [] }
        let end = 16 + UInt64(ld32(base + 4))
        var at: UInt64 = 16
        var out: [(name: String, offset: UInt64, length: UInt64)] = []
        let want = Array(prefix.utf8)
        while at + 12 <= end {
            let nameLength = UInt64(ld32(base + at)), dataLength = UInt64(ld32(base + at + 4)), dataOffset = UInt64(ld32(base + at + 8))
            guard nameLength >= 1 else { break }
            var bytes: [UInt8] = []
            var i: UInt64 = 0
            while i + 1 < nameLength { bytes.append(UInt8(truncatingIfNeeded: load8(base + at + 12 + i))); i += 1 }
            if bytes.count >= want.count && bytes[..<want.count].elementsEqual(want) {
                out.append((String(decoding: bytes, as: UTF8.self), dataOffset, dataLength))
            }
            at += (12 + nameLength + 3) & ~3
        }
        return out
    }

    /// A file's bytes, copied.
    public func bytes(offset: UInt64, length: UInt64) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Int(length))
        var i = 0
        while i < out.count { out[i] = UInt8(truncatingIfNeeded: load8(base + offset + UInt64(i))); i += 1 }
        return out
    }
}
