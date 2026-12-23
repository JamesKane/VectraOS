// [BM] Hardware is leased, never owned (design 05). The first pieces: the ROOT LEASE, a claim on every physical address that is not
// memory the system manages, and the WINDOW derived from it: device registers (or firmware tables) mapped into a domain, as Device
// memory, by `vm_map` of the window handle. `lease(op, ...)` is the one call for the family (the ceiling of 64 calls decided the merge):
//     op 0 ROOT (lease handle, rsdp address): the root lease; the caller's domain needs the HARDWARE authority.
//     op 1 WINDOW(parent, base, length, type): a window on [base, base + length) of a lease, or of a window (WindowTable.swift). Pages, inside the
//       parent, none of them memory; type 0 Device, 1 WriteCombine, 2 Cached.
//     op 17 DERIVE(lease, vectors, base, length): a child lease over the same pages with `vectors` of the parent's vector budget (below, Lines);
//       base and length 0, 0 (the parent's whole range) are all that is built: any other range answers `invalid`.
//     op 11 STATE(lease) also answers the vectors the lease can still spend and its whole budget.
// A lease and a window name a run of physical pages: first page in the data word's low 32 bits, the page count in the high 32.

enum Hardware {
    static let opRoot: UInt64 = 0, opWindow: UInt64 = 1
    /// The highest physical page a lease can name (16 TiB).
    static let rootPages: UInt64 = 0xffff_ffff

    static func pack(page: UInt64, pages: UInt64) -> UInt64 { page | pages << 32 }
    static func page(_ data: UInt64) -> UInt64 { data & 0xffff_ffff }
    static func pages(_ data: UInt64) -> UInt64 { data >> 32 }

    /// Memory types of the loader's map (include/handoff.h) that a window never reaches: RAM, the kernel, the handoff, the boot
    /// filesystem and the crash log. Everything else (ACPI tables, MMIO, the framebuffer, firmware, gaps) can be leased.
    static func isMemoryType(_ type: UInt64) -> Bool {
        type == 1 || type == 7 || type == 8 || type == 9 || type == 10 || type == 11 || type == 13 || type == 14
    }

    /// Whether any byte of `[base, base + length)` is memory the system manages or the loader placed something in.
    static func touchesMemory(_ base: UInt64, _ length: UInt64) -> Bool {
        let end = base + length
        if Handoff.isPresent {
            let table = Handoff.word(12), count = Handoff.word(13)
            var i: UInt64 = 0
            while i < count {
                let e = table + i * 24
                let b = Crucible.readWord(e), size = Crucible.readWord(e + 8)
                if isMemoryType(Crucible.readWord(e + 16) & 0xffff_ffff), b < end, b + size > base { return true }
                i += 1
            }
        }
        var pa = base
        while pa < end {                                                       // the frame table, for what a loader's map did not say
            if FrameTable.state(of: pa) != nil { return true }
            pa += 4096
        }
        return false
    }

    static func lease(_ table: UInt64, _ arena: (Kind) -> UInt64, domain: UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64 = 0, _ a5: UInt64 = 0) -> SyscallResult {
        switch op {
        case opRoot:
            guard Domain.authority(domain) & Domain.authorityHardware != 0 else { return SyscallResult(status: .noRights) }
            guard let made = Arena.allocate(arena(.lease), data: pack(page: 0, pages: rootPages), owner: CapTable.owner(table)) else { return SyscallResult(status: .noMemory) }
            Lines.openBudget(lease: made.index)
            LeaseNotices.reset(lease: made.index)
            let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits)
            guard let h = CapTable.install(table, kind: .lease, index: made.index, objectGeneration: made.generation, rights: rights) else {
                Lines.endBudget(lease: made.index)
                Arena.destroy(arena(.lease), made.index, generation: made.generation)
                return SyscallResult(status: .noMemory)
            }
            return SyscallResult(status: .ok, r1: h.raw, r2: Handoff.isPresent ? Handoff.word(14) : 0)
        case opWindow:
            return window(table, arena, parent: a1, base: a2, length: a3, type: a4)
        case 17:
            guard a3 == 0, a4 == 0 else { return SyscallResult(status: .invalid) }          // a narrower range: reserved, not built
            return derive(table, arena, a1, vectors: a2)
        case 2, 3, 4, 14, 16:
            return line(table, arena, domain: domain, op: op, a1, a2, a3, a4, a5)
        case 15:
            return destroy(table, arena, a1)
        case 12, 13:
            return trap(table, arena, domain: domain, op: op, a1, a2, a3, a4)
        case 9, 10, 11:
            return end(table, arena, op: op, a1, a2)
        case IoPorts.opPorts:
            return IoPorts.grant(table, arena, lease: a1, domain: a2, base: a3, count: a4)
        case LeaseNotices.opNotify:
            return LeaseNotices.notify(table, arena, a1, signal: a2, quiescing: a3, clear: a4)
        case 8:
            return platform(table, arena, lease: a1, what: a2)
        case 5, 6, 7, 20:
            return stream(table, arena, domain: domain, op: op, a1, a2, a3, a4, a5)
        default:
            return SyscallResult(status: .invalid)
        }
    }

    /// lease op 1 WINDOW(parent, base, length, type). `noRights` for memory and for a PCI bus that nothing decodes; `invalid` past the parent.
    static func window(_ table: UInt64, _ arena: (Kind) -> UInt64, parent a1: UInt64, base: UInt64, length: UInt64, type: UInt64) -> SyscallResult {
        guard base & 4095 == 0, length & 4095 == 0, length > 0, base < 1 << 44, length < 1 << 44, type <= Access.cachedWindow else { return SyscallResult(status: .invalid) }
        var kind = Kind.lease
        if case .entry(let named) = CapTable.find(table, Handle(raw: a1), kind: nil, need: Rights(bits: 0)), named.kind == .window { kind = .window }
        let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: kind, need: kind == .window ? .destroy : .manage, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(kind), e.index) }
        let lease = kind == .window ? Arena.tag(arena(.window), e.index) - 1 : e.index
        guard Arena.tag(arena(.lease), lease) == 0 else { return SyscallResult(status: .revoked) }                 // quiescing or clear
        let data = Arena.data(arena(kind), e.index)
        let count = length >> 12
        guard base >> 12 <= pages(data), count <= pages(data) - base >> 12 else { return SyscallResult(status: .invalid) }        // OutOfRange
        let first = page(data) + base >> 12
        guard !touchesMemory(first << 12, length), !Ecam.refuses(first << 12, length) else { return SyscallResult(status: .noRights) }
        let covers = pack(page: first, pages: count)
        guard let made = Arena.allocate(arena(.window), data: covers, owner: CapTable.owner(table)) else { return SyscallResult(status: .noMemory) }
        Arena.setTag(arena(.window), made.index, lease + 1)
        let entered = WindowTable.enter(arena(.window), made.index, generation: made.generation, data: covers, type: type, lease: lease,
                                        parent: kind == .window ? (e.index, e.objectGeneration) : nil)
        guard entered == .ok else { Arena.destroy(arena(.window), made.index, generation: made.generation); return SyscallResult(status: entered) }
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.mapRead.bits | Rights.mapWrite.bits)
        let h = CapTable.install(table, kind: .window, index: made.index, objectGeneration: made.generation, rights: rights)
        // Ended meanwhile, the lease or the parent: its ender may have scanned before the entry was there, so the maker ends what it made.
        let over = Arena.tag(arena(.lease), lease) != 0 || (kind == .window && Arena.liveGeneration(arena(.window), e.index) != e.objectGeneration)
        guard !over, let h else { endHeld(.window, arena, made.index, generation: made.generation); return SyscallResult(status: over ? .revoked : .noMemory) }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// vm_map of a window: the pages of it from `offset`, with the window's type. `busy`: it is divided.
    static func map(_ table: UInt64, _ arena: (Kind) -> UInt64, dom: UInt64, window: UInt64, offset: UInt64, length: UInt64, hint: UInt64, want: Access) -> SyscallResult {
        let (ds, d) = CapTable.resolve(table, Handle(raw: dom), kind: .domain, need: .manage, arena: arena)
        guard ds == .ok, let d else { return SyscallResult(status: ds) }
        defer { Arena.unpin(arena(.domain), d.index) }
        let (ws, w) = CapTable.resolve(table, Handle(raw: window), kind: .window, need: Syscall.needed(want), arena: arena)
        guard ws == .ok, let w else { return SyscallResult(status: ws) }
        defer { Arena.unpin(arena(.window), w.index) }
        let data = Arena.data(arena(.window), w.index)
        guard !want.canExec else { return SyscallResult(status: .noRights) }
        guard let type = WindowTable.typeToMap(w.index) else { return SyscallResult(status: .busy) }
        let owner = Arena.tag(arena(.window), w.index)
        let (st, va) = Domain.mapDevice(Arena.data(arena(.domain), d.index), firstPage: page(data), objectPages: pages(data), offset: offset / 4096,
                                        pages: length / 4096, hint: hint, access: want, ceiling: Syscall.ceiling(w.rights), type: type, lease: owner, window: w.index + 1) {
            (owner == 0 || Arena.tag(arena(.lease), owner - 1) == LeaseState.held) && Arena.liveGeneration(arena(.window), w.index) == w.objectGeneration
        }
        return SyscallResult(status: st, r1: va)
    }
}

// MARK: lines (design 05 §3)
// A Line is a Signal underneath: the interrupts it holds raise its bits (a wired line bit 0, a message line bit i for its vector i), so a Wait_Set
// watches it as it watches a Signal. Each interrupt reaches the kernel as a KEY below `Lines.keys` that the Crucible defines (arm64: a GIC SPI's
// id, or 1024 + an ITS event; amd64: core * 256 + the IDT vector), and each is steered to one core, the cores online taken in turn.
//     lease op 2 LINE(lease, number, flags: bit 0 level, bit 1 active low) -> line handle (GRANT, DESTROY, INSPECT, WAIT): a wired interrupt,
//       masked by the kernel as it is taken
//     lease op 3 ACK(line, bits): the bits are cleared (0: all of the line's) and a wired line unmasked
//     lease op 4 INFO(line) -> the time of the last interrupt (ns), how many have come, and a word: the number (wired) or requester id (message)
//       in bits 0-31, the core that took the last interrupt in bits 32-39, bit 40 for a message line, its vectors in bits 48-55
//     lease op 14 MESSAGE(lease, requester, flags: bit 0 MSI-X, count, buffer) -> line handle: `count` message vectors of a PCI function (the
//       requester id, bus << 8 | device << 3 | function, its PCI segment in bits 16-31; on arm64 the IORT gives its ITS DeviceID; MSI: 1;
//       MSI-X: 1 to 32), vector i raising bit i, never masked by the kernel (an edge has nothing to hold down: a driver masks its vectors in the device); three words a vector to the buffer: the address
//       and data the device writes, and the core the vector reaches
//     lease op 16 STEER(line, bit, core) -> for a message vector, the address and data the device writes from now on: vector `bit` of the line
//       (a wired line: 0) moved to `core` (the line needs DESTROY, as its holder). `busy` if a wired interrupt cannot move now (amd64: in
//       service), `invalid` for a core not started or past the controller's reach. Where keys differ by core (amd64) the vector takes a key of
//       the new core and the old key stays an alias of the entry, so an interrupt already sent still lands, until the vector moves again or the
//       line ends; the driver writes the new address and data into the device. On arm64 the device writes what it did.
// The table (one frame): word 0 the lock, word 1 the next core in turn, entries of two words from word 8: (key + 1) | bit << 13 | message << 18 |
// core << 24 | number << 32, and the record. A second frame maps each key to its entry + 1 (a byte), so an interrupt finds its line in one load.
// Signal record words 5 to 9: the number or requester id, the time, the count, the core of the last interrupt, message | vectors << 8.
enum Lines {
    /// Vectors in the machine, wired and message together: one frame of two-word entries after the header, so every walk under the lock is
    /// bounded by it. Keys fit a 4 KiB byte map.
    static let slots: UInt64 = 252, keys: UInt64 = 4096, maxVectors: UInt64 = 32
    private static let tLock: UInt64 = 0, tTurn: UInt64 = 1, tFrom: UInt64 = 8
    private static let rNumber: UInt64 = 5, rTime: UInt64 = 6, rCount: UInt64 = 7, rCore: UInt64 = 8, rFlags: UInt64 = 9
    nonisolated(unsafe) private static var stored: UInt64 = 0
    nonisolated(unsafe) private static var storedMap: UInt64 = 0
    static var table: UInt64 { unsafe stored }
    private static var map: UInt64 { unsafe storedMap }
    private static func lock() { unsafe CoreWorld.lock(Crucible.pointer(table)) }
    private static func unlock() { unsafe CoreWorld.unlock(Crucible.pointer(table)) }

    static func boot() -> Bool {
        guard let t = FrameTable.alloc() else { return false }
        guard let m = FrameTable.alloc() else { FrameTable.free(t); return false }
        guard let c = FrameTable.alloc() else { FrameTable.free(t); FrameTable.free(m); return false }
        guard let b = FrameTable.alloc() else { FrameTable.free(t); FrameTable.free(m); FrameTable.free(c); return false }
        unsafe stored = t; unsafe storedMap = m; unsafe storedCharges = c; unsafe storedBudgets = b
        return LeaseNotices.boot() && WindowTable.boot()                 // the lease notices' and the windows' tables go with the budgets
    }
    /// What `bind` or `message` made, or why not: busy (the number is held), limit (no entry or vector left, or past the lease's budget), invalid (the
    /// controller has no such input), unsupported (no message interrupts here, or not for this requester), noMemory.
    enum Made { case line(UInt64), refused(Status)
        var record: UInt64? { if case .line(let r) = self { return r }; return nil }
        var why: Status { if case .refused(let s) = self { return s }; return .ok } }
    static func shutdown() {
        if table != 0 {
            FrameTable.free(table); FrameTable.free(map); FrameTable.free(charges); FrameTable.free(budgets)
            unsafe stored = 0; unsafe storedMap = 0; unsafe storedCharges = 0; unsafe storedBudgets = 0
        }
        LeaseNotices.shutdown(); WindowTable.shutdown()
    }

    // MARK: vector budgets (design 07 §4: charged to the lease that binds them)
    // Each lease has a budget of vectors: the root lease all of the table's, a lease derived from another the count carved out of its parent's.
    // A wired line spends one, a message line one a vector; a lease can spend what it has less what it has carved out for its children
    // (`given`) and what its lines hold. A line's vectors come back when the line ends (each table entry names the lease and generation it was
    // charged to, so a line that outlives its lease charges nothing), and a child's whole budget comes back to its parent when the child is
    // severed. Budget word of lease i (a frame of 512): total | given << 16 | (parent index + 1) << 32 | live << 48. Under the table's lock.
    static let maxLeases: UInt64 = 512
    private static let live: UInt64 = 1 << 48
    nonisolated(unsafe) private static var storedCharges: UInt64 = 0
    nonisolated(unsafe) private static var storedBudgets: UInt64 = 0
    private static var charges: UInt64 { unsafe storedCharges }
    private static var budgets: UInt64 { unsafe storedBudgets }
    private static func budget(_ lease: UInt64) -> UInt64 { Crucible.readWord(budgets + lease * 8) }
    private static func setBudget(_ lease: UInt64, _ w: UInt64) { Crucible.writeWord(budgets + lease * 8, w) }
    private static func charge(_ i: UInt64) -> UInt64 { Crucible.readWord(charges + i * 8) }
    private static func setCharge(_ i: UInt64, _ v: UInt64) { Crucible.writeWord(charges + i * 8, v) }
    private static func chargeWord(_ lease: (index: UInt64, generation: UInt64)) -> UInt64 { (lease.index + 1) | lease.generation << 16 }

    /// What `lease` may still spend (the lines lock held): its total, less what it gave its children and what its lines hold. nil: no budget.
    private static func spendable(_ lease: (index: UInt64, generation: UInt64)) -> UInt64? {
        guard lease.index < maxLeases else { return nil }
        let w = budget(lease.index)
        guard w & live != 0 else { return nil }
        let held = chargeWord(lease)
        var spent: UInt64 = 0, i: UInt64 = 0
        while i < slots { if word(i) != 0, charge(i) == held { spent += 1 }; i += 1 }
        let total = w & 0xffff, given = w >> 16 & 0xffff
        return total >= given + spent ? total - given - spent : 0
    }

    /// Why `lease` cannot spend `need` vectors now (the lock held): `limit` past its budget, `revoked` with none (severed); nil if it can.
    private static func refused(_ lease: (index: UInt64, generation: UInt64), need: UInt64) -> Status? {
        guard let can = spendable(lease) else { return .revoked }
        return need <= can ? nil : .limit
    }
    /// A new root lease's budget: every vector of the table.
    static func openBudget(lease: UInt64) {
        guard table != 0, lease < maxLeases else { return }
        lock(); setBudget(lease, live | slots); unlock()
    }
    /// `count` vectors carved out of `parent`'s budget for its new child `child`: `invalid` past the parent's whole budget,
    /// `limit` past what it can spend now, `revoked` if it has no budget now (severed meanwhile).
    static func carve(parent: (index: UInt64, generation: UInt64), child: UInt64, count: UInt64) -> Status {
        guard table != 0, child < maxLeases else { return .noMemory }
        lock(); defer { unlock() }
        guard let can = spendable(parent) else { return .revoked }
        guard count <= budget(parent.index) & 0xffff else { return .invalid }          // OutOfRange: more than the parent was ever given
        guard count <= can else { return .limit }
        setBudget(parent.index, budget(parent.index) &+ count << 16)
        setBudget(child, live | count | (parent.index + 1) << 32)
        return .ok
    }
    /// The lease's budget ends (it is severed): what it held goes back to its parent, whole. Its children are orphans now (`orphan`).
    static func endBudget(lease: UInt64) {
        guard table != 0, lease < maxLeases else { return }
        lock(); defer { unlock() }
        let w = budget(lease)
        guard w & live != 0 else { return }
        let parent = w >> 32 & 0xffff
        if parent != 0, parent <= maxLeases, budget(parent - 1) & live != 0 {
            let pw = budget(parent - 1), given = pw >> 16 & 0xffff, total = w & 0xffff
            setBudget(parent - 1, pw & ~(0xffff << 16) | (given >= total ? given - total : 0) << 16)
        }
        setBudget(lease, 0)
    }
    /// A lease whose budget is live and whose parent's is not (its parent was severed): it is severed in turn, by the core that takes it here
    /// (LeaseEnd.swift). It is alive while its budget is, which ends under this lock, so it is pinned before it can go.
    static func orphan(_ leases: UInt64) -> LeaseOrphan {
        guard table != 0 else { return .none }
        lock(); defer { unlock() }
        var i: UInt64 = 0, taken = false
        while i < maxLeases {
            let w = budget(i), parent = w >> 32 & 0xffff
            if w & live != 0, parent != 0, parent > maxLeases || budget(parent - 1) & live == 0, let g = Arena.liveGeneration(leases, i) {
                if Arena.tag(leases, i) < LeaseState.severing, case .pinned = Arena.pin(leases, i, generation: g) {
                    if Arena.raiseTag(leases, i, to: LeaseState.severing) < LeaseState.severing { return .claimed(i) }
                    Arena.unpin(leases, i)                                                    // another core named it meanwhile; not its last pin, as it is alive
                }
                taken = true
            }
            i += 1
        }
        return taken ? .taken : .none
    }
    /// STATE's figures: what the lease can still spend, and its total (0, 0 with no budget).
    static func budgetOf(_ lease: (index: UInt64, generation: UInt64)) -> (spendable: UInt64, total: UInt64) {
        guard table != 0 else { return (0, 0) }
        lock(); defer { unlock() }
        guard let can = spendable(lease) else { return (0, 0) }
        return (can, budget(lease.index) & 0xffff)
    }

    private static func word(_ i: UInt64) -> UInt64 { Crucible.readWord(table + (tFrom + i * 2) * 8) }
    private static func record(_ i: UInt64) -> UInt64 { Crucible.readWord(table + (tFrom + i * 2 + 1) * 8) }
    private static func setEntry(_ i: UInt64, _ w: UInt64, _ rec: UInt64) {
        Crucible.writeWord(table + (tFrom + i * 2) * 8, w); Crucible.writeWord(table + (tFrom + i * 2 + 1) * 8, rec)
    }
    private static func key(_ w: UInt64) -> UInt64 { (w & 0x1fff) - 1 }
    private static func isMessage(_ w: UInt64) -> Bool { w >> 18 & 1 != 0 }
    private static func pack(key: UInt64, bit: UInt64, message: Bool, core: Int, number: UInt64) -> UInt64 {
        (key + 1) | bit << 13 | (message ? 1 << 18 : 0) | UInt64(core & 0xff) << 24 | number << 32
    }
    /// The entry + 1 a key names (0: none).
    private static func mapped(_ key: UInt64) -> UInt64 { Crucible.readWord(map + (key & ~7)) >> ((key & 7) * 8) & 0xff }
    private static func setMapped(_ key: UInt64, _ v: UInt64) {
        let at = map + (key & ~7), shift = (key & 7) * 8
        Crucible.writeWord(at, Crucible.readWord(at) & ~(0xff << shift) | (v & 0xff) << shift)
    }
    /// The core the next interrupt goes to: each in turn.
    private static func nextCore() -> Int {
        let n = UInt64(Crucible.coreCount > 0 ? Crucible.coreCount : 1), at = table + tTurn * 8
        let c = Crucible.readWord(at) % n
        Crucible.writeWord(at, c + 1)
        return Int(c)
    }
    private static func freeEntry(after: UInt64 = 0) -> UInt64? {
        var i = after
        while i < slots { if word(i) == 0 { return i }; i += 1 }
        return nil
    }
    private static func freeKey(core: Int) -> UInt64? {
        let (from, to) = Crucible.vectorKeys(core: core)
        var k = from
        while k < to, k < keys { if mapped(k) == 0 { return k }; k += 1 }
        return nil
    }

    /// Masks every wired interrupt at the controller (a warm boot hands the controller on: nothing wired may fire into the next kernel).
    static func maskAll() {
        guard table != 0 else { return }
        var i: UInt64 = 0
        while i < slots {
            let w = word(i)
            if w != 0, !isMessage(w) { Crucible.lineMask(w >> 32, key: key(w), masked: true) }
            i += 1
        }
    }

    /// Binds wired interrupt `number` to a new line, steered to the next core; its record.
    static func bind(number: UInt64, level: Bool, activeLow: Bool, charge lease: (index: UInt64, generation: UInt64)? = nil) -> Made {
        guard table != 0, let rec = Signals.create() else { return .refused(.noMemory) }
        lock()
        var i: UInt64 = 0
        while i < slots {
            let w = word(i)
            if w != 0, !isMessage(w), w >> 32 == number { unlock(); FrameTable.free(rec); return .refused(.busy) }   // taken already
            i += 1
        }
        if let lease, let why = refused(lease, need: 1) { unlock(); FrameTable.free(rec); return .refused(why) }
        let core = nextCore()
        let k: UInt64? = Crucible.wiredKeyIsNumber ? (number < keys ? number : nil) : freeKey(core: core)
        guard let e = freeEntry(), let k, mapped(k) == 0 else {
            unlock(); FrameTable.free(rec); return .refused(Crucible.wiredKeyIsNumber && number >= keys ? .invalid : .limit)
        }
        Crucible.writeWord(rec + rNumber * 8, number); Crucible.writeWord(rec + rFlags * 8, 0)
        setEntry(e, pack(key: k, bit: 0, message: false, core: core, number: number), rec)
        setMapped(k, e + 1)
        if let lease { setCharge(e, chargeWord(lease)) }
        // the controller is written under the lock, as fire, ack and steer write it: an IOAPIC's index and data registers are one pair
        if Crucible.lineConfigure(number, key: k, core: core, level: level, activeLow: activeLow) {
            Crucible.lineMask(number, key: k, masked: false)
            unlock()
            return .line(rec)
        }
        setMapped(k, 0); setEntry(e, 0, 0); setCharge(e, 0); unlock()
        FrameTable.free(rec)
        return .refused(.invalid)
    }

    /// `count` message vectors for PCI function `requester`, each steered to the next core; its record. Writes three words a vector at `out`
    /// (a kernel frame): the address and data the device writes, and the core.
    static func message(requester: UInt64, count: UInt64, into out: UInt64, charge lease: (index: UInt64, generation: UInt64)? = nil) -> Made {
        guard table != 0, count >= 1, count <= maxVectors else { return .refused(.invalid) }
        guard Crucible.messageReady else { return .refused(.unsupported) }
        guard let rec = Signals.create() else { return .refused(.noMemory) }
        Crucible.writeWord(rec + rNumber * 8, requester); Crucible.writeWord(rec + rFlags * 8, 1 | count << 8)
        lock()
        var made: UInt64 = 0, after: UInt64 = 0
        var why: Status = .ok
        if let lease, let no = refused(lease, need: count) { why = no; made = count }
        while made < count {
            let core = nextCore()
            guard let e = freeEntry(after: after), let k = freeKey(core: core) else { why = .limit; break }
            let programmed = Crucible.messageProgram(requester: requester, key: k, core: core)
            guard programmed.status == .ok else { why = programmed.status; break }
            setEntry(e, pack(key: k, bit: made, message: true, core: core, number: requester), rec)
            setMapped(k, e + 1)
            if let lease { setCharge(e, chargeWord(lease)) }
            Crucible.writeWord(out + made * 24, programmed.address); Crucible.writeWord(out + made * 24 + 8, programmed.data)
            Crucible.writeWord(out + made * 24 + 16, UInt64(core))
            after = e + 1; made += 1
        }
        if why != .ok { release(rec) }
        unlock()
        guard why == .ok else { FrameTable.free(rec); return .refused(why) }
        return .line(rec)
    }

    /// Takes every entry of `rec` out of the table (the lock held): a wired interrupt masked, a message vector's translation undone.
    private static func release(_ rec: UInt64) {
        var i: UInt64 = 0
        while i < slots {
            if record(i) == rec {
                let w = word(i), k = key(w)
                setMapped(k, 0); setEntry(i, 0, 0); setCharge(i, 0)
                if isMessage(w) { Crucible.messageRelease(requester: w >> 32, key: k) } else { Crucible.lineMask(w >> 32, key: k, masked: true) }
            }
            i += 1
        }
        dropAliases()
    }

    /// Clears every key that names an entry no longer in use (a moved vector's old key): one pass over the map, a constant.
    private static func dropAliases() {
        var k: UInt64 = 0
        while k < keys {
            let e = mapped(k)
            if e != 0, e > slots || word(e - 1) == 0 { setMapped(k, 0) }
            k += 1
        }
    }

    /// Moves vector `bit` of a line (a wired line: 0) to `core` (lease op 16). Where keys differ by core it takes a free key of the new core,
    /// and the old key stays an alias of the entry, so an interrupt already on its way still lands; an alias from an earlier move goes. A message
    /// vector: what the device writes from now on.
    static func steer(_ rec: UInt64, bit: UInt64, core: Int) -> (status: Status, address: UInt64, data: UInt64) {
        guard table != 0, bit < maxVectors, core >= 0, core < Crucible.coreCount else { return (.invalid, 0, 0) }
        lock(); defer { unlock() }
        var e: UInt64 = 0
        while e < slots, !(record(e) == rec && word(e) != 0 && (word(e) >> 13) & 31 == bit) { e += 1 }
        guard e < slots else { return (.invalid, 0, 0) }
        let w = word(e), old = key(w), message = isMessage(w)
        var to = old
        if message || !Crucible.wiredKeyIsNumber {
            let (from, end) = Crucible.vectorKeys(core: core)
            guard from < end else { return (.invalid, 0, 0) }                                // past the cores the controller reaches
            if old < from || old >= end {
                guard let k = freeKey(core: core) else { return (.limit, 0, 0) }
                to = k
            }
        }
        let moved = Crucible.lineMove(w >> 32, message: message, key: old, to: to, from: Int(w >> 24 & 0xff), core: core)
        guard moved.status == .ok else { return moved }
        if to != old {
            var k: UInt64 = 0
            while k < keys { if k != old, mapped(k) == e + 1 { setMapped(k, 0) }; k += 1 }
            setMapped(to, e + 1)
        }
        setEntry(e, pack(key: to, bit: bit, message: message, core: core, number: w >> 32), rec)
        return moved
    }

    /// The key a wired line on `number` is reached by (tests).
    static func key(forNumber number: UInt64) -> UInt64? {
        guard table != 0 else { return nil }
        var i: UInt64 = 0
        while i < slots { let w = word(i); if w != 0, !isMessage(w), w >> 32 == number { return key(w) }; i += 1 }
        return nil
    }
    /// Whether an interrupt on `key` reaches a line (tests).
    static func isMapped(_ key: UInt64) -> Bool { table != 0 && key < keys && mapped(key) != 0 }
    /// The key of vector `bit` of a line (tests).
    static func key(of rec: UInt64, bit: UInt64) -> UInt64? {
        guard table != 0 else { return nil }
        var i: UInt64 = 0
        while i < slots { if record(i) == rec, (word(i) >> 13) & 31 == bit { return key(word(i)) }; i += 1 }
        return nil
    }

    /// The interrupt of `key` has arrived (the handler: nothing here sleeps or waits long): a wired one masked; stamped, counted, raised.
    static func fire(key k: UInt64) {
        guard table != 0, k < keys else { return }
        lock()
        let e = mapped(k)
        if e != 0, e <= slots {
            let w = word(e - 1), rec = record(e - 1)
            if rec != 0 {
                if !isMessage(w) { Crucible.lineMask(w >> 32, key: k, masked: true) }
                Crucible.writeWord(rec + rTime * 8, Crucible.nanoseconds())
                Crucible.writeWord(rec + rCount * 8, Crucible.readWord(rec + rCount * 8) &+ 1)
                Crucible.writeWord(rec + rCore * 8, UInt64(Crucible.currentCore))
                Signals.raise(rec, 1 << ((w >> 13) & 31))
            }
        }
        unlock()
    }

    /// The line's end: out of the table, so no interrupt reaches the record; wired ones masked, message ones untranslated.
    static func close(_ rec: UInt64) {
        lock(); release(rec); unlock()
        Signals.close(rec)
    }

    /// The bits of a line (all of them: 0) taken back, and a wired line unmasked.
    static func ack(_ rec: UInt64, bits: UInt64) {
        let flags = Crucible.readWord(rec + rFlags * 8)
        let all: UInt64 = flags & 1 != 0 ? (flags >> 8 >= 64 ? ~0 : (1 << (flags >> 8)) - 1) : 1
        Signals.clear(rec, bits == 0 ? all : bits & all)
        guard flags & 1 == 0 else { return }
        lock()
        var i: UInt64 = 0
        while i < slots {
            if record(i) == rec { Crucible.lineMask(word(i) >> 32, key: key(word(i)), masked: false) }
            i += 1
        }
        unlock()
    }

    /// INFO's third word.
    static func info(_ rec: UInt64) -> (time: UInt64, count: UInt64, word: UInt64) {
        let flags = Crucible.readWord(rec + rFlags * 8)
        let w = Crucible.readWord(rec + rNumber * 8) & 0xffff_ffff | (Crucible.readWord(rec + rCore * 8) & 0xff) << 32 | (flags & 1) << 40 | (flags >> 8 & 0xff) << 48
        return (Crucible.readWord(rec + rTime * 8), Crucible.readWord(rec + rCount * 8), w)
    }
}

extension Hardware {
    /// lease op 8 PLATFORM(lease, what): facts of the machine the loader found. what 0: the boot framebuffer -> base, size, and one word of width,
    /// height, stride (16 bits each) and format << 48 (1 RGBX, 2 BGRX); `invalid` when there is none.
    static func platform(_ table: UInt64, _ arena: (Kind) -> UInt64, lease: UInt64, what: UInt64) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, Handle(raw: lease), kind: .lease, need: .inspect, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        Arena.unpin(arena(.lease), e.index)
        guard what == 0, Handoff.isPresent, Handoff.word(32) != 0 else { return SyscallResult(status: .invalid) }
        let size = Handoff.word(34), line = Handoff.word(35)
        let packed = (size & 0xffff) | (size >> 32 & 0xffff) << 16 | (line & 0xffff) << 32 | (line >> 32 & 0xff) << 48
        return SyscallResult(status: .ok, r1: Handoff.word(32), r2: Handoff.word(33), r3: packed)
    }
}

extension Hardware {
    static func line(_ table: UInt64, _ arena: (Kind) -> UInt64, domain: UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64, _ a5: UInt64) -> SyscallResult {
        switch op {
        case 2, 14:
            if op == 2 { guard a3 & ~3 == 0, a2 < 1024 else { return SyscallResult(status: .invalid) } }
            else { guard a2 < 1 << 32, a3 & ~1 == 0, a4 >= 1, a4 <= Lines.maxVectors, a3 & 1 != 0 || a4 == 1 else { return SyscallResult(status: .invalid) } }
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: .manage, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.lease), e.index) }
            guard Arena.tag(arena(.lease), e.index) == 0 else { return SyscallResult(status: .revoked) }
            let rec: UInt64
            if op == 2 {
                switch Lines.bind(number: a2, level: a3 & 1 != 0, activeLow: a3 & 2 != 0, charge: (e.index, e.objectGeneration)) {
                case .refused(let why): return SyscallResult(status: why)
                case .line(let r): rec = r
                }
            } else {
                guard let list = FrameTable.alloc() else { return SyscallResult(status: .noMemory) }
                defer { FrameTable.free(list) }
                switch Lines.message(requester: a2, count: a4, into: list, charge: (e.index, e.objectGeneration)) {
                case .refused(let why): return SyscallResult(status: why)
                case .line(let r): rec = r
                }
                guard UserMemory.write(domain, a5, words: a4 * 3, from: list) else { Lines.close(rec); return SyscallResult(status: .invalid) }
            }
            guard let made = Arena.allocate(arena(.line), data: rec, owner: CapTable.owner(table)) else { Lines.close(rec); return SyscallResult(status: .noMemory) }
            let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.waitFor.bits)
            guard let h = CapTable.install(table, kind: .line, index: made.index, objectGeneration: made.generation, rights: rights) else {
                Arena.destroy(arena(.line), made.index, generation: made.generation)
                return SyscallResult(status: .noMemory)
            }
            Arena.setTag(arena(.line), made.index, e.index + 1)
            guard Arena.tag(arena(.lease), e.index) == 0 else { Arena.destroy(arena(.line), made.index, generation: made.generation); return SyscallResult(status: .revoked) }
            return SyscallResult(status: .ok, r1: h.raw)
        case 3, 4:
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .line, need: op == 3 ? .waitFor : .inspect, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.line), e.index) }
            let rec = Arena.data(arena(.line), e.index)
            if op == 3 { Lines.ack(rec, bits: a2); return SyscallResult(status: .ok) }
            let i = Lines.info(rec)
            return SyscallResult(status: .ok, r1: i.time, r2: i.count, r3: i.word)
        case 16:                                                                    // STEER(line, bit, core): the holder's, so DESTROY
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .line, need: .destroy, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.line), e.index) }
            guard a2 < Lines.maxVectors, a3 < 256 else { return SyscallResult(status: .invalid) }
            let moved = Lines.steer(Arena.data(arena(.line), e.index), bit: a2, core: Int(a3))
            return SyscallResult(status: moved.status, r1: moved.address, r2: moved.data)
        default:
            return SyscallResult(status: .invalid)
        }
    }

    /// lease op 15 DESTROY(handle): ends one Window, Line or Stream (the handle needs DESTROY). Every handle to it, in every domain, is then
    /// `revoked`; a line's interrupts are released (a wired one masked) and a stream's pins dropped. A window is unmapped from every domain
    /// that mapped it before the call returns, and so is every window made of it.
    static func destroy(_ table: UInt64, _ arena: (Kind) -> UInt64, _ a1: UInt64) -> SyscallResult {
        let (st, kind, _) = CapTable.info(table, Handle(raw: a1))
        guard st == .ok else { return SyscallResult(status: st) }
        guard kind == .window || kind == .line || kind == .stream else { return SyscallResult(status: .invalid) }
        let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: kind, need: .destroy, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        if kind == .window { WindowTable.end(arena, e.index, generation: e.objectGeneration) } else { Arena.destroy(arena(kind), e.index, generation: e.objectGeneration) }
        Arena.unpin(arena(kind), e.index)
        return SyscallResult(status: .ok)
    }

    /// A window or lease ended by its maker's domain ending (the reap's sweep), at the generation the sweep saw: a window is unmapped from every
    /// domain as DESTROY does, and a lease is severed as END with GONE does, before the object goes.
    static func endHeld(_ kind: Kind, _ arena: (Kind) -> UInt64, _ i: UInt64, generation g: UInt64) {
        let base = arena(kind)
        guard case .pinned = Arena.pin(base, i, generation: g) else { return }                   // ended meanwhile: its ender severs
        if kind == .lease { sever(arena, lease: i) }
        if kind == .window { WindowTable.end(arena, i, generation: g) } else { Arena.destroy(base, i, generation: g) }
        Arena.unpin(base, i)
    }
}

// MARK: streams (design 05 §5)
// A Stream is a device's DMA identity (a PCI requester id) held by one owner. `stream_attach` names the pages of a Memory object the device may
// reach and returns the device address of each page (a page list, one word each, written to the caller's buffer): the physical addresses on a machine
// without an IOMMU, the addresses in the device's own table on one with. The pages are pinned until `detach` or until the stream ends.
//     lease op 5 STREAM(lease, requester id) -> stream handle (GRANT, DESTROY, INSPECT, MANAGE)
//     lease op 6 ATTACH(stream, memory, offset, length, buffer) -> pages attached; the memory handle needs MAP_READ and MAP_WRITE
//     lease op 7 DETACH(stream, memory, offset, length)
//     lease op 20 REACH(stream, base, length, device base): the RAM the device can address, and where it finds the first byte of it. It only ever
//       narrows (`invalid`: not inside the reach now, or another offset than one set before), and not once a page is attached (`busy`)
// ATTACH answers physical addresses less the reach's offset, and refuses (`invalid`) a page outside it.
// Record: word 0 lock, word 1 requester id, words 2 to 4 the reach (base, end, offset; end 0: all of RAM), words 8 on: attachments of three words (header frame + 1, first page, pages).
enum Streams {
    static let maxAttachments: UInt64 = 160, maxPagesPerCall: UInt64 = 512
    private static let wLock: UInt64 = 0, wId: UInt64 = 1, wFrom: UInt64 = 8
    private static func lock(_ s: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(s + wLock * 8)) }
    private static func unlock(_ s: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(s + wLock * 8)) }
    static func create(requester: UInt64) -> UInt64? {
        guard let s = FrameTable.alloc() else { return nil }
        Crucible.writeWord(s + wId * 8, requester)
        return s
    }
    /// The physical addresses the device reaches, and what one is more than the device's own for it (modulo 2^64).
    struct Reach: Equatable {
        var base: UInt64 = 0, end: UInt64 = ~0, offset: UInt64 = 0
        var range: (base: UInt64, end: UInt64) { (base, end) }
    }
    static func reach(_ s: UInt64) -> Reach { lock(s); defer { unlock(s) }; return reachLocked(s) }
    private static func reachLocked(_ s: UInt64) -> Reach {
        let end = Crucible.readWord(s + 3 * 8)
        return end == 0 ? Reach() : Reach(base: Crucible.readWord(s + 2 * 8), end: end, offset: Crucible.readWord(s + 4 * 8))
    }
    static func narrow(_ s: UInt64, to r: Reach) -> Status {
        lock(s); defer { unlock(s) }
        let now = reachLocked(s)
        guard r.base >= now.base, r.end <= now.end, now == Reach() || r.offset == now.offset else { return .invalid }
        var i: UInt64 = 0
        while i < maxAttachments { if Crucible.readWord(s + (wFrom + i * 3) * 8) != 0 { return .busy }; i += 1 }
        Crucible.writeWord(s + 2 * 8, r.base); Crucible.writeWord(s + 3 * 8, r.end); Crucible.writeWord(s + 4 * 8, r.offset)
        return .ok
    }
    /// The device address of page `index` of `header` (no IOMMU); `nil`: the device does not reach it.
    static func deviceAddress(_ header: UInt32, _ index: UInt64, _ r: Reach) -> UInt64? {
        let at = UInt64(MemoryObject.present(header, index)) << 12
        return at >= r.base && at < r.end ? at &- r.offset : nil
    }

    /// Pins `pages` pages from `first`, whose device addresses were made by `reach`; false if the stream is full, or its reach is another by now.
    static func attach(_ s: UInt64, header: UInt32, first: UInt64, pages: UInt64, reach: Reach) -> Bool {
        lock(s); defer { unlock(s) }
        guard reachLocked(s) == reach else { return false }
        var i: UInt64 = 0
        while i < maxAttachments {
            let at = s + (wFrom + i * 3) * 8
            if Crucible.readWord(at) == 0 {
                Crucible.writeWord(at, UInt64(header) + 1); Crucible.writeWord(at + 8, first); Crucible.writeWord(at + 16, pages)
                MemoryObject.hold(header)
                return true
            }
            i += 1
        }
        return false
    }
    static func detach(_ s: UInt64, header: UInt32, first: UInt64, pages: UInt64) -> Bool {
        lock(s); defer { unlock(s) }
        var i: UInt64 = 0
        while i < maxAttachments {
            let at = s + (wFrom + i * 3) * 8
            if Crucible.readWord(at) == UInt64(header) + 1, Crucible.readWord(at + 8) == first, Crucible.readWord(at + 16) == pages {
                Crucible.writeWord(at, 0)
                uncount(header)
                MemoryObject.release(header)
                return true
            }
            i += 1
        }
        return false
    }
    private static func uncount(_ header: UInt32) {
        MemoryObject.letGo(header)
    }
    static func close(_ s: UInt64) {
        var i: UInt64 = 0
        while i < maxAttachments {
            let at = s + (wFrom + i * 3) * 8
            let h = Crucible.readWord(at)
            if h != 0 { let header = UInt32(truncatingIfNeeded: h - 1); Crucible.writeWord(at, 0); uncount(header); MemoryObject.release(header) }
            i += 1
        }
        FrameTable.free(s)
    }
}

extension Hardware {
    static func stream(_ table: UInt64, _ arena: (Kind) -> UInt64, domain: UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64, _ a5: UInt64) -> SyscallResult {
        if op == 5 {
            guard a2 < 1 << 16 else { return SyscallResult(status: .invalid) }
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: .manage, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.lease), e.index) }
            guard Arena.tag(arena(.lease), e.index) == 0 else { return SyscallResult(status: .revoked) }
            guard let rec = Streams.create(requester: a2) else { return SyscallResult(status: .noMemory) }
            guard let made = Arena.allocate(arena(.stream), data: rec, owner: CapTable.owner(table)) else { Streams.close(rec); return SyscallResult(status: .noMemory) }
            let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits)
            guard let h = CapTable.install(table, kind: .stream, index: made.index, objectGeneration: made.generation, rights: rights) else {
                Arena.destroy(arena(.stream), made.index, generation: made.generation)
                return SyscallResult(status: .noMemory)
            }
            Arena.setTag(arena(.stream), made.index, e.index + 1)
            guard Arena.tag(arena(.lease), e.index) == 0 else { Arena.destroy(arena(.stream), made.index, generation: made.generation); return SyscallResult(status: .revoked) }
            return SyscallResult(status: .ok, r1: h.raw)
        }
        if op == 20 {
            guard a2 & 4095 == 0, a3 & 4095 == 0, a4 & 4095 == 0, a3 > 0, a2 < 1 << 52, a3 <= 1 << 52 - a2, a4 <= 0 &- a3 else { return SyscallResult(status: .invalid) }
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .stream, need: .manage, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.stream), e.index) }
            return SyscallResult(status: Streams.narrow(Arena.data(arena(.stream), e.index), to: Streams.Reach(base: a2, end: a2 + a3, offset: a2 &- a4)))
        }
        // 6 and 7: a stream and a memory object
        guard a3 & 4095 == 0, a4 & 4095 == 0, a4 > 0, a4 >> 12 <= Streams.maxPagesPerCall else { return SyscallResult(status: .invalid) }
        let (ss, se) = CapTable.resolve(table, Handle(raw: a1), kind: .stream, need: .manage, arena: arena)
        guard ss == .ok, let se else { return SyscallResult(status: ss) }
        defer { Arena.unpin(arena(.stream), se.index) }
        let need = Rights(bits: Rights.mapRead.bits | Rights.mapWrite.bits)
        let (ms, me) = CapTable.resolve(table, Handle(raw: a2), kind: .memory, need: need, arena: arena)
        guard ms == .ok, let me else { return SyscallResult(status: ms) }
        defer { Arena.unpin(arena(.memory), me.index) }
        let data = Arena.data(arena(.memory), me.index)
        let header = MemoryObject.header(data), first = a3 >> 12, count = a4 >> 12
        guard first + count <= MemoryObject.pages(data) else { return SyscallResult(status: .invalid) }
        let rec = Arena.data(arena(.stream), se.index)
        if op == 7 { return SyscallResult(status: Streams.detach(rec, header: header, first: first, pages: count) ? .ok : .invalid) }
        guard op == 6, let list = FrameTable.alloc() else { return SyscallResult(status: op == 6 ? .noMemory : .invalid) }
        defer { FrameTable.free(list) }
        guard MemoryObject.keep(header, upTo: first + count) else { return SyscallResult(status: .invalid) }      // no shrink from here to the detach
        let reach = Streams.reach(rec)
        var attached = false
        defer { if !attached { MemoryObject.letGo(header) } }
        var i: UInt64 = 0
        while i < count {                                                                          // every page present and private to the object
            switch MemoryObject.touch(header, first + i) {
            case .frame: break
            case .hole, .past: return SyscallResult(status: .invalid)                              // a hole of a paged object is its pager's to fill, not ours
            case .noFrame: return SyscallResult(status: .noMemory)
            }
            guard let at = Streams.deviceAddress(header, first + i, reach) else { return SyscallResult(status: .invalid) }
            Crucible.writeWord(list + i * 8, at)
            i += 1
        }
        guard UserMemory.write(domain, a5, words: count, from: list) else { return SyscallResult(status: .invalid) }
        guard Streams.attach(rec, header: header, first: first, pages: count, reach: reach) else { return SyscallResult(status: .limit) }
        attached = true
        return SyscallResult(status: .ok, r1: count)
    }
}

// MARK: the ordered end of a lease (design 05 section 4)
// A lease is Held until its grantor ends it. `END` (needs DESTROY) from Held makes it Quiescing and answers `busy`: its holders watch `STATE`
// and stop their devices; `DONE` (needs MANAGE) severs, and so does a second END or END with GONE (bit 0 of the flags: the device is gone, do not
// wait). Severing destroys every window, line and stream the lease made (their handles are `revoked` in every domain, lines masked and out of the
// table, stream pins released) and unmaps every device mapping of it in every domain, so a stray access afterwards is a page fault.
//     lease op 9 END(lease, flags)    op 10 DONE(lease)    op 11 STATE(lease) -> 0 held, 1 quiescing, 2 clear
extension Hardware {
    static func end(_ table: UInt64, _ arena: (Kind) -> UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64) -> SyscallResult {
        guard a2 & ~1 == 0 else { return SyscallResult(status: .invalid) }
        let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: op == 9 ? .destroy : (op == 10 ? .manage : .inspect), arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.lease), e.index) }
        let state = Arena.tag(arena(.lease), e.index)
        switch op {
        case 11:
            let b = Lines.budgetOf((e.index, e.objectGeneration))
            return SyscallResult(status: .ok, r1: LeaseState.told(state), r2: b.spendable, r3: b.total)
        case 9:
            if a2 & 1 == 0, LeaseEnd<Parts>.quiesce(arena, e.index) { return SyscallResult(status: .busy) }
            sever(arena, lease: e.index)
            return SyscallResult(status: .ok)
        default:
            guard state != 0 else { return SyscallResult(status: .invalid) }                                // END first
            sever(arena, lease: e.index)
            return SyscallResult(status: .ok)
        }
    }

    /// Severs a lease, which the caller pins, and every lease derived from it, at any depth (LeaseEnd.swift): both are clear when it returns.
    static func sever(_ arena: (Kind) -> UInt64, lease: UInt64) { LeaseEnd<Parts>.sever(arena, lease) }

    /// What a lease is made of, and where its state and budget are.
    enum Parts: LeaseEndWorld {
        static func state(_ arena: (Kind) -> UInt64, _ lease: UInt64) -> UInt64 { Arena.tag(arena(.lease), lease) }
        static func raise(_ arena: (Kind) -> UInt64, _ lease: UInt64, to v: UInt64) -> UInt64 { Arena.raiseTag(arena(.lease), lease, to: v) }
        static func takeApart(_ arena: (Kind) -> UInt64, _ lease: UInt64) {
            WindowTable.severing(arena(.window), lease: lease)
            let kinds: InlineArray<3, Kind> = [.line, .stream, .trap]
            for n in kinds.indices {
                let base = arena(kinds[n])
                var i: UInt64 = 0
                while i < Arena.capacity(base) {
                    if let g = Arena.liveGeneration(base, i), Arena.tag(base, i) == lease + 1 { Arena.destroy(base, i, generation: g) }      // by the generation seen: a handle's DESTROY may end it meanwhile
                    i += 1
                }
            }
            Domain.severDevice(lease: lease + 1, domains: arena(.domain))
            WindowTable.severed(arena(.window))
            IoPorts.drop(lease: lease + 1, domains: arena(.domain))          // its port ranges closed on every core
        }
        static func endBudget(_ lease: UInt64) { Lines.endBudget(lease: lease) }
        static func orphan(_ arena: (Kind) -> UInt64) -> LeaseOrphan { Lines.orphan(arena(.lease)) }
        static func unpin(_ arena: (Kind) -> UInt64, _ lease: UInt64) { Arena.unpin(arena(.lease), lease) }
        static func tell(_ lease: UInt64, _ told: UInt64) { LeaseNotices.moved(lease: lease, to: told) }
        static func pause() { Crucible.relax() }
    }

    /// lease op 17 DERIVE(lease, vectors, base, length) -> a child lease (GRANT, DESTROY, INSPECT, MANAGE) over the parent's pages, with `vectors` of the
    /// parent's vector budget carved out for it (0, or the argument left out: none, so a child that is to bind lines is given them by name).
    /// The parent needs MANAGE and to be held; `limit` past what it can spend. The child ends in order as any lease does, and with its parent:
    /// severing a lease severs everything derived from it. Severed, its budget goes back to its parent whole.
    static func derive(_ table: UInt64, _ arena: (Kind) -> UInt64, _ a1: UInt64, vectors: UInt64) -> SyscallResult {
        guard vectors <= Lines.slots else { return SyscallResult(status: .invalid) }
        let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: .manage, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.lease), e.index) }
        guard Arena.tag(arena(.lease), e.index) == 0 else { return SyscallResult(status: .revoked) }
        guard let made = Arena.allocate(arena(.lease), data: Arena.data(arena(.lease), e.index), owner: CapTable.owner(table)) else { return SyscallResult(status: .noMemory) }
        LeaseNotices.reset(lease: made.index)
        let carved = Lines.carve(parent: (e.index, e.objectGeneration), child: made.index, count: vectors)
        guard carved == .ok else { Arena.destroy(arena(.lease), made.index, generation: made.generation); return SyscallResult(status: carved) }
        let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits)
        guard let h = CapTable.install(table, kind: .lease, index: made.index, objectGeneration: made.generation, rights: rights) else {
            endHeld(.lease, arena, made.index, generation: made.generation)       // its parent's end on another core may be at it: waited for
            return SyscallResult(status: .noMemory)
        }
        // The parent's end meanwhile finds the child, by its budget: the maker is refused rather than handed a lease that has ended or will.
        guard Arena.tag(arena(.lease), e.index) == 0 else {
            if case .pinned = Arena.pin(arena(.lease), made.index, generation: made.generation) { sever(arena, lease: made.index); Arena.unpin(arena(.lease), made.index) }
            return SyscallResult(status: .revoked)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }
}

// MARK: Trap (design 05 section 3)
// A Trap is a scoped call to firmware: a closed set of functions, fixed at mint by a bit mask, never a raw firmware id.
//     function 0 PROBE (arm64: the PSCI version; amd64: the ACPI RSDP)   1 SYSTEM_RESET   2 SYSTEM_OFF (a reset or off that works does not return)
//     3 WARM_BOOT(request): replace the running kernel and bootfs with ones in the caller's memory (core/WarmBoot.swift); does not return when it works
//     4 TRACE(memory, hz) -> the cores: turn the kernel's sampler on, into the Memory (trace(6)'s region; it needs MAP_READ and MAP_WRITE, every page present),
//       at `hz` samples a second on each core; memory 0 turns it off. Both answer with the number of cores, and leave one sample, the call's own.
//     lease op 12 TRAP(lease, mask) -> trap handle (GRANT, DESTROY, INSPECT, INVOKE); the lease needs MANAGE and to be Held
//     lease op 13 TRAP_CALL(trap, function) -> the function's value; a function outside the mask is `noRights`, a lease past Held `revoked`
// The arena data word is the mask; the owner word's high half the lease's index + 1, as for windows, lines and streams.
extension Hardware {
    static let trapFunctions: UInt64 = 5

    static func trap(_ table: UInt64, _ arena: (Kind) -> UInt64, domain: UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64) -> SyscallResult {
        if op == 12 {
            guard a2 != 0, a2 >> trapFunctions == 0 else { return SyscallResult(status: .invalid) }
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: .manage, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.lease), e.index) }
            guard Arena.tag(arena(.lease), e.index) == 0 else { return SyscallResult(status: .revoked) }
            guard let made = Arena.allocate(arena(.trap), data: a2, owner: CapTable.owner(table)) else { return SyscallResult(status: .noMemory) }
            let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.invoke.bits)
            guard let h = CapTable.install(table, kind: .trap, index: made.index, objectGeneration: made.generation, rights: rights) else {
                Arena.destroy(arena(.trap), made.index, generation: made.generation)
                return SyscallResult(status: .noMemory)
            }
            Arena.setTag(arena(.trap), made.index, e.index + 1)
            guard Arena.tag(arena(.lease), e.index) == 0 else { Arena.destroy(arena(.trap), made.index, generation: made.generation); return SyscallResult(status: .revoked) }
            return SyscallResult(status: .ok, r1: h.raw)
        }
        let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .trap, need: .invoke, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.trap), e.index) }
        guard a2 < trapFunctions else { return SyscallResult(status: .invalid) }
        guard Arena.data(arena(.trap), e.index) >> a2 & 1 != 0 else { return SyscallResult(status: .noRights) }
        let lease = Arena.tag(arena(.trap), e.index)
        guard lease != 0, Arena.tag(arena(.lease), lease - 1) == 0 else { return SyscallResult(status: .revoked) }
        if a2 == 3 {                                                                 // WARM_BOOT(request): the caller's kernel, bootfs and command line
            let staged = WarmBoot.stage(domain: domain, header: a3)
            guard staged.status == .ok else { return SyscallResult(status: staged.status) }
            let r = Crucible.firmware(3, staged.control, 0)                           // does not return when it works
            return SyscallResult(status: r.status, r1: r.value)
        }
        if a2 == 4 { return sampler(table, arena, memory: a3, hz: a4) }
        let r = Crucible.firmware(a2, a3, a4)
        return SyscallResult(status: r.status, r1: r.value)
    }

    private static func sampler(_ table: UInt64, _ arena: (Kind) -> UInt64, memory: UInt64, hz: UInt64) -> SyscallResult {
        let cores = UInt64(Scheduler.coreCount)
        if memory == 0 { Sample.stop(); Sample.askForPoint(); return SyscallResult(status: .ok, r1: cores) }
        let need = Rights(bits: Rights.mapRead.bits | Rights.mapWrite.bits)
        let (ms, me) = CapTable.resolve(table, Handle(raw: memory), kind: .memory, need: need, arena: arena)
        guard ms == .ok, let me else { return SyscallResult(status: ms) }
        defer { Arena.unpin(arena(.memory), me.index) }
        let data = Arena.data(arena(.memory), me.index)
        let header = MemoryObject.header(data), pages = MemoryObject.pages(data)
        guard MemoryObject.flags(header) & (MemoryObject.flagResizable | MemoryObject.flagPaged | MemoryObject.flagUncached) == 0 else { return SyscallResult(status: .invalid) }   // its frames are kept by address: they must stay
        guard pages <= Sample.maxPages, !Sample.on else { return SyscallResult(status: .invalid) }
        var frames = InlineArray<512, UInt64>(repeating: 0)
        var p: UInt64 = 0
        while p < pages {
            guard MemoryObject.fill(header, p) != 0 else { return SyscallResult(status: .noMemory) }
            frames[Int(p)] = UInt64(MemoryObject.present(header, p)) << 12
            p += 1
        }
        let gen = me.objectGeneration
        guard Arena.retain(arena(.memory), me.index, generation: gen) else { return SyscallResult(status: .revoked) }
        guard Sample.start(frames: frames, pages: pages, hz: hz, cores: Int(cores), holding: (me.index, gen)) else {
            Arena.release(arena(.memory), me.index, generation: gen)
            return SyscallResult(status: .invalid)
        }
        Sample.askForPoint()
        return SyscallResult(status: .ok, r1: cores)
    }
}
