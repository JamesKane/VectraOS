// [BM] debug(op, ...): one call for inspecting and stopping other domains' threads (design 10, as far as QEMU needs it). A debugger holds INSPECT
// and DEBUG on a Domain or Thread handle (domain_create and thread_create give them). A stop is a count on the thread: a counted thread is parked
// where the scheduler would pick it (so one on another core stops at its next entry to the kernel), and the last resume wakes it. What is not built:
// the `Stop` capability that a dying debugger releases (stops are released by `resume` only), a domain-wide stop, the interposed fault endpoint,
// the debug registers. Memory goes in whole words through mappings that allow the access, in pieces of at most 32 words.
//   op 0 THREADS(domain, cursor, out, max) -> how many written, the next cursor: thread ids (arena index | generation << 24) from slot `cursor`
//   op 1 OPEN(domain, id) -> a Thread handle with INSPECT and DEBUG
//   op 2 STOP(thread), op 3 RESUME(thread) -> the stop count now
//   op 4 REGS_GET(thread, out, words) -> words written; the thread must not be running (`busy`)
//   op 5 REGS_SET(thread, in, words): the thread must be parked (`busy` otherwise)
//   op 6 MEM_READ(domain, address, out, words), op 7 MEM_WRITE(domain, address, in, words) -> words moved
enum Debug {
    static let maxWords: UInt64 = 32

    static func call(_ table: UInt64, _ arena: (Kind) -> UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64, caller: UInt64, domain: UInt64) -> SyscallResult {
        guard caller != 0 else { return SyscallResult(status: .invalid) }
        switch op {
        case 0, 1, 6, 7:
            let need = op == 7 ? Rights(bits: Rights.inspect.bits | Rights.debug.bits) : Rights.inspect
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .domain, need: need, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.domain), e.index) }
            let rec = Arena.data(arena(.domain), e.index)
            switch op {
            case 0: return threads(table, arena, rec, cursor: a2, out: a3, max: a4, caller: caller, domain: domain)
            case 1: return open(table, arena, rec, id: a2)
            default: return memory(rec, write: op == 7, address: a2, buffer: a3, words: a4, caller: caller, domain: domain)
            }
        case 2, 3, 4, 5:
            let need = op == 4 ? Rights.inspect : Rights(bits: Rights.inspect.bits | Rights.debug.bits)
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .thread, need: need, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.thread), e.index) }
            let t = Arena.data(arena(.thread), e.index)
            guard t != caller else { return SyscallResult(status: .invalid) }                        // a thread never operates on itself
            switch op {
            case 2:
                let now = Thread.addStop(t, 1)
                if Thread.state(t) == .running, Thread.lastCore(t) != Crucible.currentCore { Crucible.kick(Thread.lastCore(t)) }   // it parks at once, not at its slice's end
                return SyscallResult(status: .ok, r1: now)
            case 3:
                Thread.lockStop(t)                                                                   // a core parking it holds this lock too
                let now = Thread.addStopLocked(t, -1)
                let parked = now == 0 && Thread.state(t) == .blocked && Thread.blockedOn(t) == Scheduler.parked
                Thread.unlockStop(t)
                if parked { _ = Scheduler.wake(t) }                                                  // a kill may wake it too: the claim decides
                return SyscallResult(status: .ok, r1: now)
            default: return registers(t, set: op == 5, buffer: a2, words: a3, caller: caller, domain: domain)
            }
        default: return SyscallResult(status: .invalid)
        }
    }

    private static func threads(_ table: UInt64, _ arena: (Kind) -> UInt64, _ rec: UInt64, cursor: UInt64, out: UInt64, max: UInt64, caller: UInt64, domain: UInt64) -> SyscallResult {
        let base = arena(.thread)
        let stage = Thread.messageAddress(caller)
        var n: UInt64 = 0, i = cursor
        while n < Swift.min(max, maxWords) {
            i = Arena.next(base, i) ?? Swift.max(cursor, Arena.capacity(base))                            // past the last: the cursor says so
            guard i < Arena.capacity(base) else { break }
            if !Arena.isFree(base, i) {
                let t = Arena.data(base, i)
                if Thread.domain(t) == rec, Thread.state(t) != .exited { Crucible.writeWord(stage + n * 8, Thread.selfIndex(t) | Thread.selfGeneration(t) << 24); n += 1 }
            }
            i += 1
        }
        guard n == 0 || UserMemory.write(domain, out, words: n, from: stage) else { return SyscallResult(status: .invalid) }
        return SyscallResult(status: .ok, r1: n, r2: i)
    }

    private static func open(_ table: UInt64, _ arena: (Kind) -> UInt64, _ rec: UInt64, id: UInt64) -> SyscallResult {
        let base = arena(.thread), index = id & 0xff_ffff, generation = id >> 24
        guard case .pinned = Arena.pin(base, index, generation: generation) else { return SyscallResult(status: .revoked) }
        defer { Arena.unpin(base, index) }
        guard Thread.domain(Arena.data(base, index)) == rec else { return SyscallResult(status: .invalid) }
        let rights = Rights(bits: Rights.inspect.bits | Rights.debug.bits)
        guard let h = CapTable.install(table, kind: .thread, index: index, objectGeneration: generation, rights: rights) else { return SyscallResult(status: .noMemory) }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    private static func registers(_ t: UInt64, set: Bool, buffer: UInt64, words: UInt64, caller: UInt64, domain: UInt64) -> SyscallResult {
        let n = Swift.min(words, UInt64(Crucible.frameWords))
        guard n > 0 else { return SyscallResult(status: .invalid) }
        if set {
            guard Thread.stopCount(t) > 0, Thread.state(t) == .blocked, Thread.blockedOn(t) == Scheduler.parked else { return SyscallResult(status: .busy) }
            guard UserMemory.read(domain, buffer, words: n, to: Thread.messageAddress(caller)) else { return SyscallResult(status: .invalid) }
            var i: UInt64 = 0
            while i < n { Crucible.writeWord(Thread.registers(t) + i * 8, Crucible.readWord(Thread.messageAddress(caller) + i * 8)); i += 1 }
            Crucible.confineToUser(Thread.registers(t))                                // never a privilege, port access or kernel pc from the debugger
            return SyscallResult(status: .ok, r1: n)
        }
        guard Thread.state(t) != .running else { return SyscallResult(status: .busy) }
        var i: UInt64 = 0
        while i < n { Crucible.writeWord(Thread.messageAddress(caller) + i * 8, Crucible.readWord(Thread.registers(t) + i * 8)); i += 1 }
        guard UserMemory.write(domain, buffer, words: n, from: Thread.messageAddress(caller)) else { return SyscallResult(status: .invalid) }
        return SyscallResult(status: .ok, r1: n, r2: UInt64(Crucible.frameWords))
    }

    private static func memory(_ rec: UInt64, write: Bool, address: UInt64, buffer: UInt64, words: UInt64, caller: UInt64, domain: UInt64) -> SyscallResult {
        guard words > 0, words <= maxWords, address & 7 == 0, buffer & 7 == 0 else { return SyscallResult(status: .invalid) }
        let stage = Thread.messageAddress(caller)
        if write {
            guard UserMemory.read(domain, buffer, words: words, to: stage) else { return SyscallResult(status: .invalid) }
            guard UserMemory.write(rec, address, words: words, from: stage) else { return SyscallResult(status: .invalid) }
        } else {
            guard UserMemory.read(rec, address, words: words, to: stage), UserMemory.write(domain, buffer, words: words, from: stage) else { return SyscallResult(status: .invalid) }
        }
        return SyscallResult(status: .ok, r1: words)
    }
}
