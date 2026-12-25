// [BM] The dispatcher of the calls that exist (include/athanor/abi.h): a call number and up to three argument registers in, a
// status and up to three result registers out. It touches the domain's capability table and the object arenas and nothing
// else, so the architecture's trap entry only moves registers; the host runs the same code. A number that is 0, retired
// or not yet made answers `unsupported`.

struct SyscallResult {
    var status: Status
    var r1: UInt64 = 0, r2: UInt64 = 0, r3: UInt64 = 0, r4: UInt64 = 0
    /// The caller ends here (thread_exit): the trap leaves its registers alone and takes another thread; this is the exit code.
    var endsCaller: UInt64? = nil
    /// addr_wait asks the kernel to sleep the caller on (address, expected) if it still holds: the dispatcher only checks the arguments.
    var waitsOn: (address: UInt64, expected: UInt64, deadline: UInt64)? = nil
}

enum Syscall {
    /// `table` is the calling domain's capability table; `arena` gives the arena of a kind.
    static func dispatch(table: UInt64, arena: (Kind) -> UInt64, number: UInt64, _ a0: UInt64, _ a1: UInt64, _ a2: UInt64,
                         _ a3: UInt64 = 0, _ a4: UInt64 = 0, _ a5: UInt64 = 0, caller: UInt64 = 0, domain: UInt64 = 0) -> SyscallResult {
        guard number >> 32 == 0, let call = Call(rawValue: UInt32(truncatingIfNeeded: number)) else { return SyscallResult(status: .unsupported) }
        let h = Handle(raw: a0)
        switch call {
        case .capClose:
            guard case .entry(let e) = CapTable.find(table, h, kind: nil, need: Rights(bits: 0)), e.kind == .replyToken else { return SyscallResult(status: CapTable.close(table, h)) }
            let closed = CapTable.close(table, h)
            if closed == .ok { Ipc.abandon(e) }                                                // dropped unanswered: its caller is told. Closed first (`Ipc.reply`)
            return SyscallResult(status: closed)
        case .capAttenuate:
            guard a1 >> 32 == 0 else { return SyscallResult(status: .invalid) }
            return SyscallResult(status: CapTable.attenuate(table, h, keep: Rights(bits: UInt32(truncatingIfNeeded: a1))))
        case .capCopy:
            guard a1 >> 32 == 0 else { return SyscallResult(status: .invalid) }
            if a2 != 0 {                                                                          // into another domain's table: that domain needs MANAGE
                let (ds, d) = CapTable.resolve(table, Handle(raw: a2), kind: .domain, need: .manage, arena: arena)
                guard ds == .ok, let d else { return SyscallResult(status: ds) }
                let rec = Arena.data(arena(.domain), d.index)
                defer { Arena.unpin(arena(.domain), d.index) }                                   // the record and its table stay for the whole copy
                let (s, n) = CapTable.copy(table, h, rights: Rights(bits: UInt32(truncatingIfNeeded: a1)), into: Domain.capTable(rec), arena: arena)
                return SyscallResult(status: s == .noMemory && Domain.state(rec) >= 2 ? .revoked : s, r1: n?.raw ?? 0)      // its table is shut (`takeDown`)
            }
            let (s, n) = CapTable.copy(table, h, rights: Rights(bits: UInt32(truncatingIfNeeded: a1)), arena: arena)
            return SyscallResult(status: s, r1: n?.raw ?? 0)
        case .capInfo:
            let (s, kind, rights) = CapTable.info(table, h)
            if s == .ok, kind == .memory {                         // a Memory also says its size (pages now) and flags (1 resizable, 2 paged, 4 contiguous, 8 uncached)
                let (rs, e) = CapTable.resolve(table, h, kind: .memory, need: Rights(bits: 0), arena: arena)
                if rs == .ok, let e {
                    defer { Arena.unpin(arena(.memory), e.index) }
                    let data = Arena.data(arena(.memory), e.index), header = MemoryObject.header(data)
                    let flags = MemoryObject.flags(header)
                    let pages = flags != 0 ? MemoryObject.size(header) : MemoryObject.pages(data)         // a plain Memory never changes size
                    return SyscallResult(status: s, r1: UInt64(kind.rawValue), r2: UInt64(rights.bits), r3: pages | flags << 60)
                }
            }
            if s == .ok, kind == .domain {                         // a Domain also says which it is: its index + 1 (the task of a trace id)
                let (rs, e) = CapTable.resolve(table, h, kind: .domain, need: Rights(bits: 0), arena: arena)
                if rs == .ok, let e {
                    defer { Arena.unpin(arena(.domain), e.index) }
                    return SyscallResult(status: s, r1: UInt64(kind.rawValue), r2: UInt64(rights.bits), r3: Domain.selfIndex(Arena.data(arena(.domain), e.index)) + 1)
                }
            }
            return SyscallResult(status: s, r1: UInt64(kind.rawValue), r2: UInt64(rights.bits))
        case .memCreate:
            return memCreate(table, arena, pages: a0, flags: a1, max: a2, pager: a3, stream: a4, alignLog2: a5, authority: Domain.authority(domain))
        case .vmMap:
            return vmMap(table, arena, a0, a1, offset: a2, length: a3, hint: a4, prot: a5)
        case .vmUnmap:
            return withDomain(table, arena, h) { Domain.unmap($0, va: a1, length: a2) }
        case .vmProtect:
            return withDomain(table, arena, h) { Domain.protect($0, va: a1, length: a2, prot: a3) }
        case .schedCreate:
            return schedCreate(table, arena, kind: a0, priority: a1, quantum: a2, budget: a3, period: a4)
        case .threadCreate:
            return threadCreate(table, arena, a0, a1, entry: a2, sp: a3, arg: a4, tls: a5)
        case .threadStart:
            return withThread(table, arena, h, need: .start) { Scheduler.start($0) ? .ok : .invalid }
        case .threadExit:
            return SyscallResult(status: caller == 0 ? .invalid : .ok, endsCaller: caller == 0 ? nil : a0)
        case .addrWait:
            guard a3 == 0 else { return SyscallResult(status: .unsupported) }                    // no owner yet (priority lending, with Endpoint)
            guard caller != 0, a0 & 3 == 0, a0 >= Domain.firstMappable, a0 < Crucible.userLimit else { return SyscallResult(status: .invalid) }
            return SyscallResult(status: .ok, waitsOn: (a0, a1, a2))
        case .addrWake:
            guard domain != 0, a0 & 3 == 0 else { return SyscallResult(status: .invalid) }
            return SyscallResult(status: .ok, r1: Wait.wake(domain: domain, address: a0, count: a1))
        case .domainKill:
            return domainKill(table, arena, h, code: a1)
        case .debug:
            return Debug.call(table, arena, op: a0, a1, a2, a3, a4, caller: caller, domain: domain)
        case .sched:
            return sched(table, arena, op: a0, a1, a2, a3)
        case .random:
            let r = Random.draw()
            return SyscallResult(status: .ok, r1: r.0, r2: r.1, r3: r.2, r4: r.3)
        case .doorbell:                                                                       // op 0 CREATE(signal, ring bits, gone bits), op 1 RING(doorbell)
            switch a0 {
            case 0: return Doorbells.create(table, arena, signal: Handle(raw: a1), ring: a2, gone: a3)
            case 1: return Doorbells.ring(table, arena, Handle(raw: a1))
            default: return SyscallResult(status: .invalid)
            }
        case .mem:
            return mem(table, arena, op: a0, a1, a2, a3, a4, a5)
        case .faultBind:
            return faultBind(table, arena, h, a1)
        case .logWrite:
            guard caller != 0, Domain.authority(domain) & Domain.authorityLog != 0 else { return SyscallResult(status: .noRights) }
            guard a1 <= 256, UserMemory.readBytes(domain, a0, count: a1, to: Thread.messageAddress(caller)) else { return SyscallResult(status: .invalid) }
            Crucible.consoleWrite(Thread.messageAddress(caller), a1)
            return SyscallResult(status: .ok)
        case .lease:
            return Hardware.lease(table, arena, domain: domain, op: a0, a1, a2, a3, a4, a5)
        case .domainCreate:
            return domainCreate(table, arena, authority: a0 & Domain.authority(domain))
        case .domainInfo:
            return domainInfo(table, arena, h, what: a1, from: a2)
        case .waitsetCreate:
            return waitsetCreate(table, arena)
        case .waitsetWatch:
            return waitsetWatch(table, arena, h, source: Handle(raw: a1), mask: a2, cookie: a3)
        case .waitsetWait:
            return SyscallResult(status: .invalid)            // it may sleep: the trap upcall runs it
        case .signalCreate:
            return signalCreate(table, arena)
        case .signalRaise:
            return signalRaise(table, arena, h, bits: a1)
        case .signalWait:
            return SyscallResult(status: .invalid)            // it may sleep: the trap upcall runs it
        case .endpointCreate:
            return endpointCreate(table, arena)
        case .badgeMint:
            return badgeMint(table, arena, h, value: a1)
        case .ipcCall, .ipcRecv, .ipcReply, .ipcReplyRecv:
            return SyscallResult(status: .invalid)             // these sleep and switch: the trap upcall runs them (Kernel.enter)
        case .threadInfo:
            var r = SyscallResult(status: .ok)
            let s = withThread(table, arena, h, need: .inspect) { t in r.r1 = Thread.state(t).rawValue; r.r2 = Thread.exitCode(t); return .ok }
            return s.status == .ok ? r : s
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
    static func memCreate(_ table: UInt64, _ arena: (Kind) -> UInt64, pages: UInt64, flags: UInt64, max: UInt64 = 0, pager: UInt64 = 0,
                          stream: UInt64 = 0, alignLog2: UInt64 = 0, authority: UInt64 = 0) -> SyscallResult {
        guard flags & ~63 == 0 else { return SyscallResult(status: .invalid) }
        if flags & 48 != 0 { return memCreateForStream(table, arena, pages: pages, flags: flags, stream: stream, alignLog2: alignLog2) }
        if flags & 12 != 0 { return memCreateFlagged(table, arena, pages: pages, flags: flags, max: max, pager: pager) }
        guard pages != 0 else { return SyscallResult(status: .invalid) }
        guard flags & 2 == 0 || authority & Domain.authorityMintExec != 0 else { return SyscallResult(status: .noRights) }      // Exec: only MINT_EXEC mints it
        guard let made = MemoryObject.create(arena(.memory), pages: pages, eager: flags & 1 != 0, owner: CapTable.owner(table)) else { return SyscallResult(status: .noMemory) }
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.mapRead.bits | Rights.mapWrite.bits | (flags & 2 != 0 ? Rights.mapExec.bits : 0))
        guard let h = CapTable.install(table, kind: .memory, index: made.index, objectGeneration: made.generation, rights: rights) else {
            MemoryObject.destroy(arena(.memory), made.index, generation: made.generation)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// mem_create with bit 4 (Contiguous: one physical run) or bit 5 (Uncached: no mapping of it is cached, for a device that does not see the
    /// caches), or both; every page is there now, so Eager whether or not bit 0 says so: not with Exec, Resizable or Paged. `stream` is a Stream
    /// handle with MANAGE, the right a driver attaches memory by, which keeps both for drivers. `alignLog2` is a run's alignment: 0 or 12 for a
    /// page, more for a larger power of two.
    static func memCreateForStream(_ table: UInt64, _ arena: (Kind) -> UInt64, pages: UInt64, flags: UInt64, stream: UInt64, alignLog2: UInt64) -> SyscallResult {
        guard flags & 14 == 0 else { return SyscallResult(status: .invalid) }
        let (ss, se) = CapTable.resolve(table, Handle(raw: stream), kind: .stream, need: .manage, arena: arena)
        guard ss == .ok, let se else { return SyscallResult(status: ss) }
        defer { Arena.unpin(arena(.stream), se.index) }
        guard pages != 0, alignLog2 == 0 || alignLog2 >= 12 && alignLog2 < 64 else { return SyscallResult(status: .invalid) }
        let owner = CapTable.owner(table), uncached = flags & 32 != 0 ? MemoryObject.flagUncached : 0
        guard flags & 16 != 0 || alignLog2 == 0 else { return SyscallResult(status: .invalid) }
        guard let made = flags & 16 != 0 ? MemoryObject.createContiguous(arena(.memory), pages: pages, alignLog2: alignLog2, owner: owner, flags: uncached,
                                                                                       reach: Streams.reach(Arena.data(arena(.stream), se.index)).range)
                : MemoryObject.createUncached(arena(.memory), pages: pages, owner: owner) else { return SyscallResult(status: .noMemory) }
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.mapRead.bits | Rights.mapWrite.bits)
        guard let h = CapTable.install(table, kind: .memory, index: made.index, objectGeneration: made.generation, rights: rights) else {
            MemoryObject.destroy(arena(.memory), made.index, generation: made.generation)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// mem_create with bit 2 (Resizable: `max` is the most pages it may reach) and/or bit 3 (Paged: `pager` is an Endpoint or Badge handle with CALL, whose
    /// server fills pages). Zero-filled only: not with Eager or Exec.
    static func memCreateFlagged(_ table: UInt64, _ arena: (Kind) -> UInt64, pages: UInt64, flags: UInt64, max: UInt64, pager: UInt64) -> SyscallResult {
        guard flags & 3 == 0 else { return SyscallResult(status: .invalid) }
        let resizable = flags & 4 != 0, paged = flags & 8 != 0
        let most = resizable ? max : pages
        var binding: (index: UInt64, generation: UInt64, badge: UInt64)? = nil
        if paged {
            guard let (es, _, badge, index, generation) = Ipc.resolve(table, Handle(raw: pager), need: Ipc.callRight) else { return SyscallResult(status: .badHandle) }
            guard es == .ok else { return SyscallResult(status: es) }
            Arena.unpin(Kernel.arena(.endpoint), index)
            binding = (index, generation, badge)
        }
        let kind = (resizable ? MemoryObject.flagResizable : 0) | (paged ? MemoryObject.flagPaged : 0)
        guard pages > 0, most >= pages else { return SyscallResult(status: .invalid) }
        guard let made = MemoryObject.createFlagged(arena(.memory), pages: pages, maxPages: most, flags: kind, pager: binding, owner: CapTable.owner(table)) else { return SyscallResult(status: .noMemory) }
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.mapRead.bits | Rights.mapWrite.bits | (resizable ? Rights.resize.bits : 0) | (paged ? Rights.manage.bits : 0))
        guard let h = CapTable.install(table, kind: .memory, index: made.index, objectGeneration: made.generation, rights: rights) else {
            MemoryObject.destroy(arena(.memory), made.index, generation: made.generation)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// mem(op, ...): op 0 RESIZE(memory, pages) -> the old size; op 1 SUPPLY(paged, first page, source, source page, count) -> pages filled. 2 and 3 are SCAN and DISCARD (not built).
    static func mem(_ table: UInt64, _ arena: (Kind) -> UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64, _ a5: UInt64) -> SyscallResult {
        switch op {
        case 0:
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .memory, need: Rights.resize, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.memory), e.index) }
            let data = Arena.data(arena(.memory), e.index), h = MemoryObject.header(data)
            guard MemoryObject.flags(h) & MemoryObject.flagResizable != 0, a2 > 0, a2 <= MemoryObject.pages(data) else { return SyscallResult(status: .invalid) }
            let r = MemoryObject.resize(h, to: a2)
            return SyscallResult(status: r.status, r1: r.old)
        case 1:
            let (ds, d) = CapTable.resolve(table, Handle(raw: a1), kind: .memory, need: .manage, arena: arena)
            guard ds == .ok, let d else { return SyscallResult(status: ds) }
            defer { Arena.unpin(arena(.memory), d.index) }
            let (ss, s) = CapTable.resolve(table, Handle(raw: a3), kind: .memory, need: Rights.mapRead, arena: arena)
            guard ss == .ok, let s else { return SyscallResult(status: ss) }
            defer { Arena.unpin(arena(.memory), s.index) }
            let dst = MemoryObject.header(Arena.data(arena(.memory), d.index)), src = MemoryObject.header(Arena.data(arena(.memory), s.index))
            let srcPages = MemoryObject.pages(Arena.data(arena(.memory), s.index))
            guard MemoryObject.flags(dst) & MemoryObject.flagPaged != 0, MemoryObject.flags(src) & MemoryObject.flagUncached == 0, a5 > 0, a5 <= 512, a2 <= MemoryObject.size(dst), a5 <= MemoryObject.size(dst) - a2,
                  a4 <= srcPages, a5 <= srcPages - a4 else { return SyscallResult(status: .invalid) }
            _ = MemoryObject.keep(src, upTo: 0)                              // a page of the source is not freed while it is copied: no shrink meanwhile
            defer { MemoryObject.letGo(src) }
            var filled: UInt64 = 0, k: UInt64 = 0
            while k < a5 {
                switch MemoryObject.supply(dst, a2 + k, copyOf: MemoryObject.present(src, a4 + k)) {
                case .filled: filled += 1
                case .there: break
                case .past: return SyscallResult(status: .invalid, r1: filled)          // shrunk meanwhile
                case .noFrame: return SyscallResult(status: .noMemory, r1: filled)
                }
                k += 1
            }
            return SyscallResult(status: .ok, r1: filled)
        case 2, 3: return SyscallResult(status: .unsupported)
        default: return SyscallResult(status: .invalid)
        }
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
        if case .entry(let named) = CapTable.find(table, Handle(raw: mem), kind: nil, need: Rights(bits: 0)), named.kind == .window {
            return Hardware.map(table, arena, dom: dom, window: mem, offset: offset, length: length, hint: hint, want: want)
        }
        let (ds, d) = CapTable.resolve(table, Handle(raw: dom), kind: .domain, need: .manage, arena: arena)
        guard ds == .ok, let d else { return SyscallResult(status: ds) }
        defer { Arena.unpin(arena(.domain), d.index) }
        let (ms, m) = CapTable.resolve(table, Handle(raw: mem), kind: .memory, need: needed(want), arena: arena)
        guard ms == .ok, let m else { return SyscallResult(status: ms) }
        defer { Arena.unpin(arena(.memory), m.index) }
        let data = Arena.data(arena(.memory), m.index)
        let type: UInt8 = MemoryObject.flags(MemoryObject.header(data)) & MemoryObject.flagUncached != 0 ? Access.uncached.bits : 0
        let (st, va) = Domain.map(Arena.data(arena(.domain), d.index), header: MemoryObject.header(data), objectPages: MemoryObject.pages(data),
                                  offset: offset / page, pages: length / page, hint: hint, access: Access(bits: want.bits | type), ceiling: Access(bits: ceiling(m.rights).bits | type), eager: false)
        return SyscallResult(status: st, r1: va)
    }
}

// MARK: scheduling contexts and threads (06 §2, 01 §2)
extension Syscall {
    /// sched_create(kind, priority, quantum, budget, period). Not gated by a ceiling or a SCHED authority (06 §2's priority ceiling is
    /// not built); the handle binds threads to it (BIND), reads it (INSPECT) and changes it (MANAGE).
    static func schedCreate(_ table: UInt64, _ arena: (Kind) -> UInt64, kind: UInt64, priority: UInt64, quantum: UInt64, budget: UInt64, period: UInt64) -> SyscallResult {
        guard let k = SchedKind(rawValue: kind) else { return SyscallResult(status: .unsupported) }          // Deadline: not yet
        guard let rec = SchedContext.create(kind: k, priority: priority, quantum: quantum, budget: budget, period: period) else { return SyscallResult(status: .invalid) }
        guard let made = Arena.allocate(arena(.schedContext), data: rec, owner: CapTable.owner(table)) else { SchedContext.release(rec); return SyscallResult(status: .noMemory) }
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits | Rights.bind.bits)
        guard let h = CapTable.install(table, kind: .schedContext, index: made.index, objectGeneration: made.generation, rights: rights) else {
            Arena.destroy(arena(.schedContext), made.index, generation: made.generation)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// sched(op, ...), call 36. op 0 CONFIGURE(sched, w1, w2): w1 = kind | priority << 8 | quantum << 32, w2 = budget | period << 32, as INFO
    /// gives them (needs MANAGE). op 1 INFO(sched) -> w1, w2, remaining (signed), throttles (needs INSPECT). op 2 BIND(thread, sched): the
    /// thread needs MANAGE, the context BIND, as thread_create's. op 3 YIELD is the trap's (it switches): here it is `invalid`.
    static func sched(_ table: UInt64, _ arena: (Kind) -> UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64) -> SyscallResult {
        switch op {
        case 0, 1:
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .schedContext, need: op == 0 ? .manage : .inspect, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.schedContext), e.index) }
            let rec = Arena.data(arena(.schedContext), e.index)
            if op == 1 {
                return SyscallResult(status: .ok, r1: SchedContext.kind(rec) | SchedContext.priority(rec) << 8 | SchedContext.quantum(rec) << 32,
                                     r2: SchedContext.budget(rec) | SchedContext.period(rec) << 32,
                                     r3: UInt64(bitPattern: SchedContext.remaining(rec)), r4: SchedContext.throttles(rec))
            }
            guard a2 & 0xffff_0000 == 0 else { return SyscallResult(status: .invalid) }
            guard let k = SchedKind(rawValue: a2 & 0xff) else { return SyscallResult(status: .unsupported) }          // Deadline: not yet
            guard let old = SchedContext.configure(rec, kind: k, priority: a2 >> 8 & 0xff, quantum: a2 >> 32, budget: a3 & 0xffff_ffff, period: a3 >> 32) else {
                return SyscallResult(status: .invalid)
            }
            SchedContext.unlockConfigure(rec)
            Scheduler.relevel(rec, from: old)
            return SyscallResult(status: .ok)
        case 2:
            let (ts, t) = CapTable.resolve(table, Handle(raw: a1), kind: .thread, need: .manage, arena: arena)
            guard ts == .ok, let t else { return SyscallResult(status: ts) }
            defer { Arena.unpin(arena(.thread), t.index) }
            let (ss, s) = CapTable.resolve(table, Handle(raw: a2), kind: .schedContext, need: .bind, arena: arena)
            guard ss == .ok, let s else { return SyscallResult(status: ss) }
            defer { Arena.unpin(arena(.schedContext), s.index) }
            let thread = Arena.data(arena(.thread), t.index)
            guard Thread.state(thread) != .exited else { return SyscallResult(status: .invalid) }
            Scheduler.bind(thread, to: Arena.data(arena(.schedContext), s.index))
            return SyscallResult(status: .ok)
        default:
            return SyscallResult(status: .invalid)                                              // 3, YIELD, never comes here from a thread
        }
    }

    static func withThread(_ table: UInt64, _ arena: (Kind) -> UInt64, _ h: Handle, need: Rights, _ body: (UInt64) -> Status) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, h, kind: .thread, need: need, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        let st = body(Arena.data(arena(.thread), e.index))
        Arena.unpin(arena(.thread), e.index)
        return SyscallResult(status: st)
    }

    /// thread_create(domain, sched, entry, sp, arg): a thread of `domain` bound to `sched`, not yet started. The domain needs MANAGE and
    /// the context BIND. The entry and the stack are the new thread's own addresses: nothing here looks at them (a bad one faults it).
    static func threadCreate(_ table: UInt64, _ arena: (Kind) -> UInt64, _ dom: UInt64, _ sched: UInt64, entry: UInt64, sp: UInt64, arg: UInt64, tls: UInt64) -> SyscallResult {
        let (ds, d) = CapTable.resolve(table, Handle(raw: dom), kind: .domain, need: .manage, arena: arena)
        guard ds == .ok, let d else { return SyscallResult(status: ds) }
        defer { Arena.unpin(arena(.domain), d.index) }
        guard Domain.state(Arena.data(arena(.domain), d.index)) == 0 else { return SyscallResult(status: .revoked) }       // a dying domain makes no thread
        let (ss, s) = CapTable.resolve(table, Handle(raw: sched), kind: .schedContext, need: .bind, arena: arena)
        guard ss == .ok, let s else { return SyscallResult(status: ss) }
        defer { Arena.unpin(arena(.schedContext), s.index) }
        guard entry < Crucible.userLimit, sp < Crucible.userLimit else { return SyscallResult(status: .invalid) }
        guard let t = Thread.create(domain: Arena.data(arena(.domain), d.index), sched: Arena.data(arena(.schedContext), s.index),
                                    entry: entry, sp: sp, arg: arg, core: Crucible.currentCore, tls: tls) else { return SyscallResult(status: .noMemory) }
        return admit(table, arena, t, into: Arena.data(arena(.domain), d.index))
    }

    /// thread_create's second half: the made thread `t` joins domain `target` (counted in, put in the arena, a handle in `table`), unless the
    /// domain began dying meanwhile.
    static func admit(_ table: UInt64, _ arena: (Kind) -> UInt64, _ t: UInt64, into target: UInt64) -> SyscallResult {
        Domain.threadAdded(target)                                        // counted in before the arena shows it: a kill's scan that finds it finds it counted
        // Made with one handle counted, this call's own, given back below: a kill meanwhile must not end the slot, and free the record, under it.
        let counting = CapTable.counting(table)
        guard let made = Arena.allocate(arena(.thread), data: t, owner: CapTable.owner(table) | (counting ? 1 << 32 : 0)) else {
            if Domain.threadEnded(target) { Domain.reap(target); Domain.reactivateRunning() }
            Thread.release(t); return SyscallResult(status: .noMemory)
        }
        Thread.setSelf(t, index: made.index, generation: made.generation)
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits | Rights.start.bits | Rights.debug.bits)
        // A domain_kill on another core may have passed between thread_create's check and the count: its scan may have missed this thread, so the
        // state is read again after the count (both sequentially consistent, Domain.threadAdded). Either the kill sees the thread, or this
        // sees the kill, or both (the thread's claim lets one of them end it).
        let dying = Domain.state(target) != 0
        guard !dying, let h = CapTable.install(table, kind: .thread, index: made.index, objectGeneration: made.generation, rights: rights) else {
            Threads.kill(t)                                               // never started: ends now, counted out (the last of a dying domain reaps it)
            Domain.reactivateRunning()                                    // a reap ran on the boot address space
            Arena.destroy(arena(.thread), made.index, generation: made.generation)
            return SyscallResult(status: dying ? .revoked : .noMemory)
        }
        if counting { Arena.releaseLiving(arena(.thread), made.index, generation: made.generation, over: { Thread.state($0) == .exited }) }
        return SyscallResult(status: .ok, r1: h.raw)
    }
}

// MARK: endpoints and badges (03 §1, §2)
extension Syscall {
    /// endpoint_create(): a new Endpoint; the handle may call, receive and reply, manage (mint badges) and grant.
    static func endpointCreate(_ table: UInt64, _ arena: (Kind) -> UInt64) -> SyscallResult {
        guard let rec = Ipc.create() else { return SyscallResult(status: .noMemory) }
        Ipc.setMaker(rec, owner: CapTable.owner(table))
        guard let made = Arena.allocate(arena(.endpoint), data: rec, owner: CapTable.owner(table)) else { FrameTable.free(rec); return SyscallResult(status: .noMemory) }
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits | Rights.call.bits | Rights.reply.bits)
        guard let h = CapTable.install(table, kind: .endpoint, index: made.index, objectGeneration: made.generation, rights: rights) else {
            Arena.destroy(arena(.endpoint), made.index, generation: made.generation)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// badge_mint(endpoint, value): a handle that calls the endpoint and arrives with `value`, which the client cannot change.
    static func badgeMint(_ table: UInt64, _ arena: (Kind) -> UInt64, _ h: Handle, value: UInt64) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, h, kind: .endpoint, need: .manage, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.endpoint), e.index) }
        guard let b = CapTable.install(table, kind: .badge, index: e.index, objectGeneration: e.objectGeneration,
                                       rights: Rights(bits: Rights.grant.bits | Rights.call.bits), extra: value) else { return SyscallResult(status: .noMemory) }
        return SyscallResult(status: .ok, r1: b.raw)
    }
}

// MARK: signals (03 §3)
extension Syscall {
    static func signalCreate(_ table: UInt64, _ arena: (Kind) -> UInt64) -> SyscallResult {
        guard let rec = Signals.create() else { return SyscallResult(status: .noMemory) }
        guard let made = Arena.allocate(arena(.signal), data: rec, owner: CapTable.owner(table)) else { FrameTable.free(rec); return SyscallResult(status: .noMemory) }
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits | Rights.raise.bits | Rights.waitFor.bits)
        guard let h = CapTable.install(table, kind: .signal, index: made.index, objectGeneration: made.generation, rights: rights) else {
            Arena.destroy(arena(.signal), made.index, generation: made.generation)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    static func signalRaise(_ table: UInt64, _ arena: (Kind) -> UInt64, _ h: Handle, bits: UInt64) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, h, kind: .signal, need: .raise, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.signal), e.index) }
        Signals.raise(Arena.data(arena(.signal), e.index), bits, handOver: .notice)
        return SyscallResult(status: .ok)
    }
}

// MARK: wait sets (03 §5)
extension Syscall {
    static func waitsetCreate(_ table: UInt64, _ arena: (Kind) -> UInt64) -> SyscallResult {
        guard let rec = WaitSets.create() else { return SyscallResult(status: .noMemory) }
        guard let made = Arena.allocate(arena(.waitSet), data: rec, owner: CapTable.owner(table)) else { WaitSets.close(rec); return SyscallResult(status: .noMemory) }
        WaitSets.setIdentity(rec, index: made.index, generation: made.generation)
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits | Rights.waitFor.bits)
        guard let h = CapTable.install(table, kind: .waitSet, index: made.index, objectGeneration: made.generation, rights: rights) else {
            Arena.destroy(arena(.waitSet), made.index, generation: made.generation)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// waitset_watch(set, source, mask, cookie): a Signal needs WAIT on the source handle, an Endpoint REPLY; mask 0 unwatches.
    static func waitsetWatch(_ table: UInt64, _ arena: (Kind) -> UInt64, _ h: Handle, source: Handle, mask: UInt64, cookie: UInt64) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, h, kind: .waitSet, need: .manage, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.waitSet), e.index) }
        guard case .entry(let src) = CapTable.find(table, source, kind: nil, need: Rights(bits: 0)) else { return SyscallResult(status: .badHandle) }
        guard src.kind == .signal || src.kind == .line || src.kind == .endpoint || src.kind == .domain else { return SyscallResult(status: .invalid) }       // a set cannot watch a set
        guard src.rights.contains(src.kind == .signal || src.kind == .line ? Rights.waitFor : src.kind == .domain ? Rights.inspect : Rights.reply) else { return SyscallResult(status: .noRights) }
        guard src.kind == .signal || src.kind == .line || mask & ~1 == 0 else { return SyscallResult(status: .invalid) }              // an endpoint has one bit
        guard case .pinned = Arena.pin(arena(src.kind), src.index, generation: src.objectGeneration) else { return SyscallResult(status: .revoked) }
        defer { Arena.unpin(arena(src.kind), src.index) }
        return SyscallResult(status: WaitSets.watch(set: Arena.data(arena(.waitSet), e.index), source: src.kind, sourceIndex: src.index,
                                                    sourceGeneration: src.objectGeneration, source: Arena.data(arena(src.kind), src.index), mask: mask, cookie: cookie))
    }
}

// MARK: domains (01 §2)
extension Syscall {
    static let killRight = Rights(bits: 1 << 8)

    /// domain_create(): an empty domain (an empty address space and a capability table) owned by the caller; the handle may manage, kill and inspect it.
    static func domainCreate(_ table: UInt64, _ arena: (Kind) -> UInt64, authority: UInt64 = 0) -> SyscallResult {
        guard let rec = Domain.create() else { return SyscallResult(status: .noMemory) }
        guard let made = Arena.allocate(arena(.domain), data: rec, owner: CapTable.owner(table)) else { Domain.destroy(rec); return SyscallResult(status: .noMemory) }
        Domain.setIdentity(rec, index: made.index, parent: CapTable.owner(table))
        Domain.setAuthority(rec, authority)
        CapTable.setCounting(Domain.capTable(rec), CapTable.counting(table))
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits | killRight.bits | Rights.debug.bits)
        guard let h = CapTable.install(table, kind: .domain, index: made.index, objectGeneration: made.generation, rights: rights) else {
            Domain.kill(rec, code: Kernel.killedExit)                      // no thread: reaped here, so the record goes with the slot
            Arena.destroy(arena(.domain), made.index, generation: made.generation)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// domain_info(domain, what, from): what 0: state (0 live, 1 dying, 2 dead: its memory and handles are given back), exit code (once it is dead), live
    /// threads. 1, what it uses: its CPU time in nanoseconds, the pages of memory in its tables. 2, whose that memory is, from address `from` on: the
    /// address to go on from (0: that was all), the pages it alone maps, its share in bytes (`Domain.shares`).
    static func domainInfo(_ table: UInt64, _ arena: (Kind) -> UInt64, _ h: Handle, what: UInt64, from: UInt64) -> SyscallResult {
        guard what <= 1 || what == 2 && from & (Domain.pageBytes - 1) == 0 && from < Crucible.userLimit else { return SyscallResult(status: .invalid) }
        let (s, e) = CapTable.resolve(table, h, kind: .domain, need: .inspect, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.domain), e.index) }
        let rec = Arena.data(arena(.domain), e.index)
        if what == 1 { return SyscallResult(status: .ok, r1: Domain.cpuTime(rec), r2: Domain.pagesPresent(rec)) }
        if what == 2 { let s = Domain.shares(rec, from: from); return SyscallResult(status: .ok, r1: s.next, r2: s.own, r3: s.bytes) }
        return SyscallResult(status: .ok, r1: Domain.toldState(rec), r2: Domain.exitCode(rec), r3: Domain.liveThreads(rec))
    }
}

extension Syscall {
    /// domain_kill(domain, code): ends the domain. It may name the caller's own (that is `exit`): the caller ends when the call returns.
    /// fault_bind(domain, endpoint): the domain's unfillable faults become calls on the endpoint (an Endpoint or Badge with CALL); 0 unbinds. MANAGE on the domain.
    static func faultBind(_ table: UInt64, _ arena: (Kind) -> UInt64, _ h: Handle, _ endpoint: UInt64) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, h, kind: .domain, need: .manage, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.domain), e.index) }
        let rec = Arena.data(arena(.domain), e.index)
        if endpoint == 0 { Domain.clearFaultBinding(rec); return SyscallResult(status: .ok) }
        guard let (es, _, badge, index, generation) = Ipc.resolve(table, Handle(raw: endpoint), need: Ipc.callRight) else { return SyscallResult(status: .badHandle) }
        guard es == .ok else { return SyscallResult(status: es) }
        defer { Arena.unpin(Kernel.arena(.endpoint), index) }
        Domain.setFaultBinding(rec, index: index, generation: generation, badge: badge)
        return SyscallResult(status: .ok)
    }

    static func domainKill(_ table: UInt64, _ arena: (Kind) -> UInt64, _ h: Handle, code: UInt64) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, h, kind: .domain, need: killRight, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.domain), e.index) }
        Domain.kill(Arena.data(arena(.domain), e.index), code: code)
        return SyscallResult(status: .ok)
    }
}
