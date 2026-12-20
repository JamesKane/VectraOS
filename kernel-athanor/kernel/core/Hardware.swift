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

    static func lease(_ table: UInt64, _ arena: (Kind) -> UInt64, domain: UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64, _ a4: UInt64 = 0, _ a5: UInt64 = 0) -> SyscallResult {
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
            guard Arena.tag(arena(.lease), e.index) == 0 else { return SyscallResult(status: .revoked) }       // quiescing or clear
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
            Arena.setTag(arena(.window), made.index, e.index + 1)
            guard Arena.tag(arena(.lease), e.index) == 0 else { Arena.destroy(arena(.window), made.index); return SyscallResult(status: .revoked) }      // ended meanwhile
            return SyscallResult(status: .ok, r1: h.raw)
        case 2, 3, 4:
            return line(table, arena, op: op, a1, a2, a3)
        case 12, 13:
            return trap(table, arena, domain: domain, op: op, a1, a2, a3, a4)
        case 9, 10, 11:
            return end(table, arena, op: op, a1, a2)
        case 8:
            return platform(table, arena, lease: a1, what: a2)
        case 5, 6, 7:
            return stream(table, arena, domain: domain, op: op, a1, a2, a3, a4, a5)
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
                                        pages: length / 4096, hint: hint, access: want, ceiling: Syscall.ceiling(w.rights), lease: Arena.tag(arena(.window), w.index))
        let owner = Arena.tag(arena(.window), w.index)
        if st == .ok, owner != 0, Arena.tag(arena(.lease), owner - 1) != 0 { Domain.severLease(owner, domains: arena(.domain)); return SyscallResult(status: .revoked) }       // severed meanwhile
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
    /// Why the last `bind` said no: busy (taken, or no slot left), invalid (the controller has no such input), noMemory.
    nonisolated(unsafe) private static var failure: Status = .busy
    static var lastFailure: Status { unsafe failure }
    static func shutdown() { if table != 0 { FrameTable.free(table); table = 0 } }
    /// Masks every bound interrupt at the controller (a warm boot hands the controller on: nothing wired may fire into the next kernel).
    static func maskAll() {
        guard table != 0 else { return }
        var i: UInt64 = 0
        while i < slots {
            let n = Crucible.readWord(table + (tFrom + i * 2) * 8)
            if n != 0 { Crucible.lineMask(n - 1, slot: i, masked: true) }
            i += 1
        }
    }

    /// Binds `number` to a new line; its record and slot.
    static func bind(number: UInt64, level: Bool, activeLow: Bool) -> (record: UInt64, slot: UInt64)? {
        guard table != 0, let rec = Signals.create() else { unsafe failure = .noMemory; return nil }
        unsafe failure = .busy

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
            unsafe failure = .invalid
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
    static func line(_ table: UInt64, _ arena: (Kind) -> UInt64, op: UInt64, _ a1: UInt64, _ a2: UInt64, _ a3: UInt64) -> SyscallResult {
        switch op {
        case 2:
            guard a3 & ~3 == 0, a2 >= 0, a2 < 1024 else { return SyscallResult(status: .invalid) }
            let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: .manage, arena: arena)
            guard s == .ok, let e else { return SyscallResult(status: s) }
            defer { Arena.unpin(arena(.lease), e.index) }
            guard Arena.tag(arena(.lease), e.index) == 0 else { return SyscallResult(status: .revoked) }
            guard let (rec, _) = Lines.bind(number: a2, level: a3 & 1 != 0, activeLow: a3 & 2 != 0) else { return SyscallResult(status: Lines.lastFailure) }
            guard let made = Arena.allocate(arena(.line), data: rec, owner: CapTable.owner(table)) else { Lines.close(rec); return SyscallResult(status: .noMemory) }
            let rights = Rights(bits: Rights.grant.bits | Rights.destroy.bits | Rights.inspect.bits | Rights.waitFor.bits)
            guard let h = CapTable.install(table, kind: .line, index: made.index, objectGeneration: made.generation, rights: rights) else {
                Arena.destroy(arena(.line), made.index)
                return SyscallResult(status: .noMemory)
            }
            Arena.setTag(arena(.line), made.index, e.index + 1)
            guard Arena.tag(arena(.lease), e.index) == 0 else { Arena.destroy(arena(.line), made.index); return SyscallResult(status: .revoked) }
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

// MARK: streams (design 05 §5)
// A Stream is a device's DMA identity (a PCI requester id) held by one owner. `stream_attach` names the pages of a Memory object the device may
// reach and returns the device address of each page (a page list, one word each, written to the caller's buffer): the physical addresses on a machine
// without an IOMMU, the addresses in the device's own table on one with. The pages are pinned until `detach` or until the stream ends.
//     lease op 5 STREAM(lease, requester id) -> stream handle (GRANT, DESTROY, INSPECT, MANAGE)
//     lease op 6 ATTACH(stream, memory, offset, length, buffer) -> pages attached; the memory handle needs MAP_READ and MAP_WRITE
//     lease op 7 DETACH(stream, memory, offset, length)
// Record: word 0 lock, word 1 requester id, words 8 on: attachments of three words (header frame + 1, first page, pages).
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
    /// The device address of page `index` of `header`: a physical address (no IOMMU).
    static func deviceAddress(_ header: UInt32, _ index: UInt64) -> UInt64 { UInt64(CorePages.lookup(header, index)) << 12 }

    /// Pins and lists `pages` pages from `first`; false if the stream is full.
    static func attach(_ s: UInt64, header: UInt32, first: UInt64, pages: UInt64) -> Bool {
        lock(s); defer { unlock(s) }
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
        if MemoryObject.flags(header) & MemoryObject.flagResizable != 0 { MemoryObject.countAttach(header, 0 &- 1) }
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
                Arena.destroy(arena(.stream), made.index)
                return SyscallResult(status: .noMemory)
            }
            Arena.setTag(arena(.stream), made.index, e.index + 1)
            guard Arena.tag(arena(.lease), e.index) == 0 else { Arena.destroy(arena(.stream), made.index); return SyscallResult(status: .revoked) }
            return SyscallResult(status: .ok, r1: h.raw)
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
        let resizable = MemoryObject.flags(header) & MemoryObject.flagResizable != 0
        let rec = Arena.data(arena(.stream), se.index)
        if op == 7 { return SyscallResult(status: Streams.detach(rec, header: header, first: first, pages: count) ? .ok : .invalid) }
        guard op == 6, let list = FrameTable.alloc() else { return SyscallResult(status: op == 6 ? .noMemory : .invalid) }
        defer { FrameTable.free(list) }
        if resizable {                                                   // counted before the size is read: a shrink that raced sees it
            MemoryObject.countAttach(header, 1)
            guard first + count <= MemoryObject.currentSize(header) else { MemoryObject.countAttach(header, 0 &- 1); return SyscallResult(status: .invalid) }
        }
        var attached = false
        defer { if resizable, !attached { MemoryObject.countAttach(header, 0 &- 1) } }
        var i: UInt64 = 0
        while i < count {                                                                          // every page present and private to the object
            guard CorePages.writable(header, first + i) != 0 else { return SyscallResult(status: .noMemory) }
            Crucible.writeWord(list + i * 8, Streams.deviceAddress(header, first + i))
            i += 1
        }
        guard UserMemory.write(domain, a5, words: count, from: list) else { return SyscallResult(status: .invalid) }
        guard Streams.attach(rec, header: header, first: first, pages: count) else { return SyscallResult(status: .limit) }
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
            return SyscallResult(status: .ok, r1: state)
        case 9:
            if state == 0, a2 & 1 == 0 { Arena.setTag(arena(.lease), e.index, 1); return SyscallResult(status: .busy) }
            sever(arena, lease: e.index)
            return SyscallResult(status: .ok)
        default:
            guard state != 0 else { return SyscallResult(status: .invalid) }                                // END first
            sever(arena, lease: e.index)
            return SyscallResult(status: .ok)
        }
    }

    static func sever(_ arena: (Kind) -> UInt64, lease: UInt64) {
        Arena.setTag(arena(.lease), lease, 2)
        for kind in [Kind.window, .line, .stream, .trap] {
            let base = arena(kind)
            var i: UInt64 = 0
            while i < Arena.capacity(base) {
                if !Arena.isFree(base, i), Arena.tag(base, i) == lease + 1 { Arena.destroy(base, i) }
                i += 1
            }
        }
        Domain.severLease(lease + 1, domains: arena(.domain))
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
                Arena.destroy(arena(.trap), made.index)
                return SyscallResult(status: .noMemory)
            }
            Arena.setTag(arena(.trap), made.index, e.index + 1)
            guard Arena.tag(arena(.lease), e.index) == 0 else { Arena.destroy(arena(.trap), made.index); return SyscallResult(status: .revoked) }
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
        guard pages <= Sample.maxPages, !Sample.on else { return SyscallResult(status: .invalid) }
        var frames = InlineArray<512, UInt64>(repeating: 0)
        var p: UInt64 = 0
        while p < pages {
            guard CorePages.writable(header, p) != 0 else { return SyscallResult(status: .noMemory) }
            frames[Int(p)] = Streams.deviceAddress(header, p)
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
