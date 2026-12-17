// [BM] The dispatcher of the calls that exist (include/athanor/abi.h): a call number and up to three argument registers in, a
// status and up to three result registers out. It touches the domain's capability table and the object arenas and nothing
// else, so the architecture's trap entry only moves registers; the host runs the same code. A number that is 0, retired
// or not yet made answers `unsupported`.

struct SyscallResult {
    var status: Status
    var r1: UInt64 = 0, r2: UInt64 = 0, r3: UInt64 = 0
}

enum Syscall {
    /// `table` is the calling domain's capability table; `arena` gives the arena of a kind.
    static func dispatch(table: UInt64, arena: (Kind) -> UInt64, number: UInt64, _ a0: UInt64, _ a1: UInt64, _ a2: UInt64,
                         _ a3: UInt64 = 0, _ a4: UInt64 = 0, _ a5: UInt64 = 0) -> SyscallResult {
        guard number >> 32 == 0, let call = Call(rawValue: UInt32(truncatingIfNeeded: number)) else { return SyscallResult(status: .unsupported) }
        let h = Handle(raw: a0)
        switch call {
        case .capClose:
            return SyscallResult(status: CapTable.close(table, h))
        case .capAttenuate:
            guard a1 >> 32 == 0 else { return SyscallResult(status: .invalid) }
            return SyscallResult(status: CapTable.attenuate(table, h, keep: Rights(bits: UInt32(truncatingIfNeeded: a1))))
        case .capCopy:
            guard a1 >> 32 == 0 else { return SyscallResult(status: .invalid) }
            let (s, n) = CapTable.copy(table, h, rights: Rights(bits: UInt32(truncatingIfNeeded: a1)), arena: arena)
            return SyscallResult(status: s, r1: n?.raw ?? 0)
        case .capInfo:
            let (s, kind, rights) = CapTable.info(table, h)
            return SyscallResult(status: s, r1: UInt64(kind.rawValue), r2: UInt64(rights.bits))
        case .memCreate:
            return memCreate(table, arena, pages: a0, flags: a1)
        case .vmMap:
            return vmMap(table, arena, a0, a1, offset: a2, length: a3, hint: a4, prot: a5)
        case .vmUnmap:
            return withDomain(table, arena, h) { Domain.unmap($0, va: a1, length: a2) }
        case .vmProtect:
            return withDomain(table, arena, h) { Domain.protect($0, va: a1, length: a2, prot: a3) }
        }
    }
}

// MARK: Memory and the address space (04 §2, §3)
extension Syscall {
    static let page: UInt64 = 4096

    /// A protection register: bits 0 read, 1 write, 2 execute; nothing else.
    static func access(_ prot: UInt64) -> Access? { prot & ~7 == 0 && prot != 0 ? Access(bits: UInt8(prot)) : nil }
    /// The map rights an access needs of a Memory handle.
    static func needed(_ a: Access) -> Rights {
        Rights(bits: (a.canRead ? Rights.mapRead.bits : 0) | (a.canWrite ? Rights.mapWrite.bits : 0) | (a.canExec ? Rights.mapExec.bits : 0))
    }
    static func ceiling(_ r: Rights) -> Access {
        Access(bits: (r.bits & Rights.mapRead.bits != 0 ? 1 : 0) | (r.bits & Rights.mapWrite.bits != 0 ? 2 : 0) | (r.bits & Rights.mapExec.bits != 0 ? 4 : 0))
    }

    /// mem_create(pages, flags): a Memory object, Zero (bit 0 of `flags` clear) or Eager, with read and write to map it. The handle
    /// has no execute: new code comes from MINT_EXEC (04 §3), not from here.
    static func memCreate(_ table: UInt64, _ arena: (Kind) -> UInt64, pages: UInt64, flags: UInt64) -> SyscallResult {
        guard flags & ~1 == 0 else { return SyscallResult(status: .invalid) }
        guard let made = MemoryObject.create(arena(.memory), pages: pages, eager: flags & 1 != 0) else { return SyscallResult(status: .noMemory) }
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.mapRead.bits | Rights.mapWrite.bits)
        guard let h = CapTable.install(table, kind: .memory, index: made.index, objectGeneration: made.generation, rights: rights) else {
            MemoryObject.destroy(arena(.memory), made.index)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// Runs `body` with the address space of the Domain `h` names (it needs MANAGE), the Domain pinned meanwhile.
    static func withDomain(_ table: UInt64, _ arena: (Kind) -> UInt64, _ h: Handle, _ body: (UInt64) -> Status) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, h, kind: .domain, need: .manage, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        let st = body(Arena.data(arena(.domain), e.index))
        Arena.unpin(arena(.domain), e.index)
        return SyscallResult(status: st)
    }

    static func vmMap(_ table: UInt64, _ arena: (Kind) -> UInt64, _ dom: UInt64, _ mem: UInt64, offset: UInt64, length: UInt64, hint: UInt64, prot: UInt64) -> SyscallResult {
        guard let want = access(prot), offset & (page - 1) == 0, length & (page - 1) == 0, length > 0 else { return SyscallResult(status: .invalid) }
        let (ds, d) = CapTable.resolve(table, Handle(raw: dom), kind: .domain, need: .manage, arena: arena)
        guard ds == .ok, let d else { return SyscallResult(status: ds) }
        defer { Arena.unpin(arena(.domain), d.index) }
        let (ms, m) = CapTable.resolve(table, Handle(raw: mem), kind: .memory, need: needed(want), arena: arena)
        guard ms == .ok, let m else { return SyscallResult(status: ms) }
        defer { Arena.unpin(arena(.memory), m.index) }
        let data = Arena.data(arena(.memory), m.index)
        let (st, va) = Domain.map(Arena.data(arena(.domain), d.index), header: MemoryObject.header(data), objectPages: MemoryObject.pages(data),
                                  offset: offset / page, pages: length / page, hint: hint, access: want, ceiling: ceiling(m.rights), eager: false)
        return SyscallResult(status: st, r1: va)
    }
}
