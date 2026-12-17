// [BM] Hardware is leased, never owned (design 05). The first pieces: the ROOT LEASE, a claim on every physical address that is not
// memory the system manages, and the WINDOW derived from it: device registers (or firmware tables) mapped into a domain, as Device
// memory, by `vm_map` of the window handle. `lease(op, ...)` is the one call for the family (the ceiling of 64 calls decided the merge):
//     op 0 ROOT (lease handle, rsdp address): the root lease; the caller's domain needs the HARDWARE authority.
//     op 1 WINDOW(lease, base, length): a window on [base, base + length) of the lease. Pages, inside the lease, none of them memory.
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

    static func lease(_ table: UInt64, _ arena: (Kind) -> UInt64, domain: UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64) -> SyscallResult {
        switch op {
        case opRoot:
            guard Domain.authority(domain) & Domain.authorityHardware != 0 else { return SyscallResult(status: .noRights) }
            guard let made = Arena.allocate(arena(.lease), data: pack(page: 0, pages: rootPages), owner: CapTable.owner(table)) else { return SyscallResult(status: .noMemory) }
            let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.manage.bits)
            guard let h = CapTable.install(table, kind: .lease, index: made.index, objectGeneration: made.generation, rights: rights) else {
                Arena.destroy(arena(.lease), made.index)
                return SyscallResult(status: .noMemory)
            }
            return SyscallResult(status: .ok, r1: h.raw, r2: Handoff.isPresent ? Handoff.word(14) : 0)
        case opWindow:
            guard a2 & 4095 == 0, a3 & 4095 == 0, a3 > 0, a2 < 1 << 44, a3 < 1 << 44 else { return SyscallResult(status: .invalid) }
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: .manage, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.lease), e.index) }
            let data = Arena.data(arena(.lease), e.index)
            let first = a2 >> 12, count = a3 >> 12
            guard first >= page(data), first + count <= page(data) + pages(data) else { return SyscallResult(status: .invalid) }        // OutOfRange
            guard !touchesMemory(a2, a3) else { return SyscallResult(status: .noRights) }
            guard let made = Arena.allocate(arena(.window), data: pack(page: first, pages: count), owner: CapTable.owner(table)) else { return SyscallResult(status: .noMemory) }
            let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.mapRead.bits | Rights.mapWrite.bits)
            guard let h = CapTable.install(table, kind: .window, index: made.index, objectGeneration: made.generation, rights: rights) else {
                Arena.destroy(arena(.window), made.index)
                return SyscallResult(status: .noMemory)
            }
            return SyscallResult(status: .ok, r1: h.raw)
        case 2, 3, 4:
            return line(table, arena, op: op, a1, a2, a3)
        default:
            return SyscallResult(status: .invalid)
        }
    }

    /// vm_map of a window: the pages of it from `offset`, as Device memory.
    static func map(_ table: UInt64, _ arena: (Kind) -> UInt64, dom: UInt64, window: UInt64, offset: UInt64, length: UInt64, hint: UInt64, want: Access) -> SyscallResult {
        let (ds, d) = CapTable.resolve(table, Handle(raw: dom), kind: .domain, need: .manage, arena: arena)
        guard ds == .ok, let d else { return SyscallResult(status: ds) }
        defer { Arena.unpin(arena(.domain), d.index) }
        let (ws, w) = CapTable.resolve(table, Handle(raw: window), kind: .window, need: Syscall.needed(want), arena: arena)
        guard ws == .ok, let w else { return SyscallResult(status: ws) }
        defer { Arena.unpin(arena(.window), w.index) }
        let data = Arena.data(arena(.window), w.index)
        guard !want.canExec else { return SyscallResult(status: .noRights) }
        let (st, va) = Domain.mapDevice(Arena.data(arena(.domain), d.index), firstPage: page(data), objectPages: pages(data), offset: offset / 4096,
                                        pages: length / 4096, hint: hint, access: want, ceiling: Syscall.ceiling(w.rights))
        return SyscallResult(status: st, r1: va)
    }
}

// MARK: lines (design 05 §3)
// A Line is an interrupt of the controller, held by its owner. It is a Signal underneath: its first bit is raised when the interrupt arrives, so a Wait_Set
// watches it (bit 0, with the registration's cookie) as it watches a Signal. The kernel masks the interrupt as it takes it; `line_ack` unmasks it.
//     lease op 2 LINE(lease, number, flags: bit 0 level, bit 1 active low) -> line handle (GRANT, DESTROY, INSPECT, WAIT)
//     lease op 3 ACK(line): the bit is cleared and the interrupt unmasked
//     lease op 4 INFO(line) -> the time of the last interrupt (ns), how many have come, the number
// Signal record words 5 to 7 hold the number, the time and the count; the table below maps a slot (what the interrupt controller delivers on amd64) to the record.
enum Lines {
    static let slots: UInt64 = 8
    private static let tLock: UInt64 = 0, tFrom: UInt64 = 8
    nonisolated(unsafe) private static var stored: UInt64 = 0
    static var table: UInt64 { get { unsafe stored } set { unsafe stored = newValue } }
    private static func lock() { unsafe CoreWorld.lock(Crucible.pointer(table)) }
    private static func unlock() { unsafe CoreWorld.unlock(Crucible.pointer(table)) }

    static func boot() -> Bool {
        guard let t = FrameTable.alloc() else { return false }
        table = t
        return true
    }
    static func shutdown() { if table != 0 { FrameTable.free(table); table = 0 } }

    /// Binds `number` to a new line; its record and slot.
    static func bind(number: UInt64, level: Bool, activeLow: Bool) -> (record: UInt64, slot: UInt64)? {
        guard table != 0, let rec = Signals.create() else { return nil }
        var found: UInt64? = nil
        lock()
        var i: UInt64 = 0
        while i < slots {
            let n = Crucible.readWord(table + (tFrom + i * 2) * 8)
            if n == number + 1 { found = nil; i = slots + 1; break }                              // taken already
            if n == 0, found == nil { found = i }
            i += 1
        }
        if let slot = found, i == slots {
            Crucible.writeWord(rec + 5 * 8, number); Crucible.writeWord(rec + 6 * 8, 0); Crucible.writeWord(rec + 7 * 8, 0)
            Crucible.writeWord(table + (tFrom + slot * 2) * 8, number + 1); Crucible.writeWord(table + (tFrom + slot * 2 + 1) * 8, rec)
            unlock()
            if Crucible.lineConfigure(number, slot: slot, level: level, activeLow: activeLow) {
                Crucible.lineMask(number, slot: slot, masked: false)
                return (rec, slot)
            }
            lock(); Crucible.writeWord(table + (tFrom + slot * 2) * 8, 0); Crucible.writeWord(table + (tFrom + slot * 2 + 1) * 8, 0); unlock()
            FrameTable.free(rec)
            return nil
        }
        unlock()
        FrameTable.free(rec)
        return nil
    }

    static func slot(forNumber number: UInt64) -> UInt64? {
        guard table != 0 else { return nil }
        var i: UInt64 = 0
        while i < slots { if Crucible.readWord(table + (tFrom + i * 2) * 8) == number + 1 { return i }; i += 1 }
        return nil
    }

    /// The interrupt of `slot` has arrived (the handler: nothing here sleeps or waits long): masked, stamped, raised.
    static func fire(slot: UInt64) {
        guard table != 0, slot < slots else { return }
        lock()
        let rec = Crucible.readWord(table + (tFrom + slot * 2 + 1) * 8)
        if rec != 0 {
            let number = Crucible.readWord(rec + 5 * 8)
            Crucible.lineMask(number, slot: slot, masked: true)
            Crucible.writeWord(rec + 6 * 8, Crucible.nanoseconds())
            Crucible.writeWord(rec + 7 * 8, Crucible.readWord(rec + 7 * 8) &+ 1)
            Signals.raise(rec, 1)
        }
        unlock()
    }

    /// The line's end: it is taken out of the table, so no interrupt reaches the record, and masked.
    static func close(_ rec: UInt64) {
        let number = Crucible.readWord(rec + 5 * 8)
        lock()
        var i: UInt64 = 0
        while i < slots {
            if Crucible.readWord(table + (tFrom + i * 2 + 1) * 8) == rec {
                Crucible.writeWord(table + (tFrom + i * 2) * 8, 0); Crucible.writeWord(table + (tFrom + i * 2 + 1) * 8, 0)
                Crucible.lineMask(number, slot: i, masked: true)
            }
            i += 1
        }
        unlock()
        Signals.close(rec)
    }

    static func ack(_ rec: UInt64) {
        Signals.clear(rec, 1)
        let number = Crucible.readWord(rec + 5 * 8)
        if let slot = slot(forNumber: number) { Crucible.lineMask(number, slot: slot, masked: false) }
    }
}

extension Hardware {
    static func line(_ table: UInt64, _ arena: (Kind) -> UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64) -> SyscallResult {
        switch op {
        case 2:
            guard a3 & ~3 == 0, a2 >= 0, a2 < 1024 else { return SyscallResult(status: .invalid) }
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: .manage, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.lease), e.index) }
            guard let (rec, _) = Lines.bind(number: a2, level: a3 & 1 != 0, activeLow: a3 & 2 != 0) else { return SyscallResult(status: .busy) }
            guard let made = Arena.allocate(arena(.line), data: rec, owner: CapTable.owner(table)) else { Lines.close(rec); return SyscallResult(status: .noMemory) }
            let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.waitFor.bits)
            guard let h = CapTable.install(table, kind: .line, index: made.index, objectGeneration: made.generation, rights: rights) else {
                Arena.destroy(arena(.line), made.index)
                return SyscallResult(status: .noMemory)
            }
            return SyscallResult(status: .ok, r1: h.raw)
        case 3, 4:
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .line, need: op == 3 ? .waitFor : .inspect, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.line), e.index) }
            let rec = Arena.data(arena(.line), e.index)
            if op == 3 { Lines.ack(rec); return SyscallResult(status: .ok) }
            return SyscallResult(status: .ok, r1: Crucible.readWord(rec + 6 * 8), r2: Crucible.readWord(rec + 7 * 8), r3: Crucible.readWord(rec + 5 * 8))
        default:
            return SyscallResult(status: .invalid)
        }
    }
}
