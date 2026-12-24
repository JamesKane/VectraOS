// [BM] A domain's capability table (design 01 §1) and the four calls on it: cap_close, cap_attenuate, cap_copy, cap_info.
// A handle names (slot, slot generation); a slot holds (kind, object index, object generation, rights). Closing a slot moves
// its generation on, so a stale handle never names the slot's next occupant; destroying an object moves *its* generation on,
// so every handle to it, in every domain, stops resolving, with no scan. `resolve` is 01 §1's `lookup`.
//
// A slot is 32 bytes: w0 slot generation (low 40 bits) and kind (bits 40..47, 0 = empty); w1 rights (low 32) and object index
// (high 32); w2 object generation; w3 the next free slot + 1 while the slot is empty. Handle generations start at 1 (0 is the
// null handle); a slot whose generation reaches the last is retired, never reused. The table has one lock (header word 6), a leaf:
// every read of a slot and every change to the slots and the free list is under it, since IPC installs into a server's table from the
// client's core while the server's threads use it on theirs. What a slot's object counts (a Badge's reference, a counted handle's
// retain and release) is done outside it.
//
// The slots are in chunks of 128, each a whole frame taken singly (01 §2 A.2, K.1). The table's first frame is its root: the 1024-byte
// header (words 0 to 6 as above, words 7 to 127 the chunks' addresses) and then the first 96 slots, so it is chunk 0 counted from the
// root's start: slot `i` is at `chunk((i + 32) / 128) + (i + 32) % 128 * 32`. A domain's table starts as its root alone; `install` adds a
// chunk when the bump reaches one not yet there, taking the frame with the lock dropped. Every slot below the bump is in a chunk that
// exists, so `find` checks the bump and then loads the chunk's address: one load more than a flat table. A table formatted over memory
// already there (`format(at:bytes:)`) has every chunk at once, `root + c * 4096`, which is the flat layout.
//
// Decisions the design leaves open, taken here: `cap_attenuate` shrinks the slot's rights IN PLACE (a second handle would
// duplicate a capability without GRANT); `cap_copy` makes a new handle in the same table (another domain's needs `Domain`, with
// slice 4) and needs GRANT; `cap_close` works on a slot whose object is already dead (it takes no pin).

enum CapTable {
    static let headerBytes: UInt64 = 1024, slotBytes: UInt64 = 32
    /// A domain's table holds 15,456 handles, in at most 121 chunks (the root's 96 slots, then 128 a chunk).
    static let limit: UInt64 = 15_456
    static let chunkSlots: UInt64 = 128, maxChunks: UInt64 = 121
    private static let headerSlots: UInt64 = headerBytes / slotBytes
    private static let wCapacity: UInt64 = 0, wFreeHead: UInt64 = 1, wUsed: UInt64 = 2, wBump: UInt64 = 3, wLock: UInt64 = 6, wChunks: UInt64 = 7
    private static func lock(_ base: UInt64) { unsafe CoreWorld.lock(Crucible.pointer(base + wLock * 8)) }
    private static func unlock(_ base: UInt64) { unsafe CoreWorld.unlock(Crucible.pointer(base + wLock * 8)) }
    /// The kind-specific rights start at bit 8 and are numbered with their kinds: until then only the common bits are known.
    static let knownRights = Rights.common | 0xff00         // the kinds' own bits (8 to 15) so far; a copy or attenuation is a subset of the source in any case

    /// A table over `bytes` of memory already there: every chunk it covers is named at once, and it never grows.
    static func format(at base: UInt64, bytes: UInt64) -> UInt64? {
        guard bytes >= headerBytes + slotBytes else { return nil }
        let capacity = min((bytes - headerBytes) / slotBytes, limit)
        header(base, capacity: capacity)
        var c: UInt64 = 0
        while c <= (capacity - 1 + headerSlots) / chunkSlots { Crucible.writeWord(base + (wChunks + c) * 8, base + c * 4096); c += 1 }
        return capacity
    }

    /// A domain's table: `root` is a frame, the table's first chunk; the rest come one frame at a time as it fills (`install`).
    static func format(root: UInt64) {
        header(root, capacity: limit)
        Crucible.writeWord(root + wChunks * 8, root)
    }

    private static func header(_ base: UInt64, capacity: UInt64) {
        var w: UInt64 = 0
        while w < headerSlots * slotBytes / 8 { Crucible.writeWord(base + w * 8, 0); w += 1 }
        Crucible.writeWord(base + wCapacity * 8, capacity)
    }

    /// The table's chunk `c` (0 is the root), 0 if it has not been added. `release` frees chunks 1 and up, which a domain's table took.
    static func chunk(_ base: UInt64, _ c: UInt64) -> UInt64 { Crucible.readWord(base + (wChunks + c) * 8) }

    /// Shuts the table for good: nothing is installed any more (`install` answers as a full table). A reap does it before it closes the handles, or
    /// a copy made into the domain from another one could land in a slot the sweep has passed, and its object never end.
    static func shut(_ base: UInt64) { lock(base); Crucible.writeWord(base + wCapacity * 8, 0); unlock(base) }

    /// Gives back the frames a domain's table took as it grew (not the root, which the caller frees).
    static func releaseChunks(_ base: UInt64) {
        var c: UInt64 = 1
        while c < maxChunks {
            let f = chunk(base, c)
            if f != 0 { FrameTable.free(f); Crucible.writeWord(base + (wChunks + c) * 8, 0) }
            c += 1
        }
    }

    /// The domain this table belongs to (its arena index + 1), word 4 of the header: what the domain makes is owned by it.
    static func owner(_ base: UInt64) -> UInt64 { Crucible.readWord(base + 32) }
    static func setOwner(_ base: UInt64, _ v: UInt64) { Crucible.writeWord(base + 32, v) }
    /// Slots that have ever been used (the table's high-water mark), and the capability in slot `i` if it holds one.
    static func bumped(_ base: UInt64) -> UInt64 { Crucible.readWord(base + wBump * 8) }
    static func entryAt(_ base: UInt64, _ i: UInt64) -> (Handle, Entry)? {
        lock(base); defer { unlock(base) }
        guard i < bumped(base) else { return nil }
        let w0 = Crucible.readWord(slot(base, i))
        let h = Handle(slot: i, generation: generation(w0))
        guard kind(w0) != 0, case .entry(let e) = findLocked(base, h, kind: nil, need: Rights(bits: 0)) else { return nil }
        return (h, e)
    }
    static func capacity(_ base: UInt64) -> UInt64 { Crucible.readWord(base + wCapacity * 8) }
    static func used(_ base: UInt64) -> UInt64 { Crucible.readWord(base + wUsed * 8) }
    /// Slot `i`'s address: its chunk's address (one load), then the place in the chunk. Only for a slot below the bump (its chunk exists).
    @inline(__always) private static func slot(_ base: UInt64, _ i: UInt64) -> UInt64 {
        let p = i + headerSlots
        return chunk(base, p / chunkSlots) + (p % chunkSlots) * slotBytes
    }
    private static func generation(_ w0: UInt64) -> UInt64 { w0 & Handle.maxGeneration }
    private static func kind(_ w0: UInt64) -> UInt32 { UInt32(truncatingIfNeeded: (w0 >> 40) & 0xff) }

    /// What a slot says about a handle.
    struct Entry { var kind: Kind; var index: UInt64; var objectGeneration: UInt64; var rights: Rights; var extra: UInt64 = 0 }
    enum Found { case entry(Entry), status(Status) }

    /// 01 §1, without the pin: the handle names the slot's current occupant, of the kind asked for (`nil`: any), with the rights.
    static func find(_ base: UInt64, _ h: Handle, kind want: Kind?, need: Rights) -> Found {
        lock(base); defer { unlock(base) }
        return findLocked(base, h, kind: want, need: need)
    }
    private static func findLocked(_ base: UInt64, _ h: Handle, kind want: Kind?, need: Rights) -> Found {
        guard h.raw != 0, h.slot < bumped(base) else { return .status(.badHandle) }          // never used: no handle names it yet
        let s = slot(base, h.slot)
        let w0 = Crucible.readWord(s)
        let gen = generation(w0)
        if h.generation < gen { return .status(.revoked) }                           // an earlier occupant: stale
        if h.generation > gen || kind(w0) == 0 { return .status(.badHandle) }        // never issued, or empty
        guard let k = Kind(rawValue: kind(w0)) else { return .status(.badHandle) }
        if let want, want != k { return .status(.badHandle) }
        let w1 = Crucible.readWord(s + 8)
        let rights = Rights(bits: UInt32(truncatingIfNeeded: w1))
        if !rights.contains(need) { return .status(.noRights) }
        return .entry(Entry(kind: k, index: w1 >> 32, objectGeneration: Crucible.readWord(s + 16), rights: rights, extra: Crucible.readWord(s + 24)))
    }

    /// Whether the table's handles are counted, so that an object of a counted kind ends at its last one closed (header word 5). Set for the
    /// first program's domain, and inherited by the domains it makes: a table of a test that makes arenas of its own is not counted.
    /// Word 5: bit 0 this, bit 1 that its being full has been told of (`Full`), under the lock.
    static func counting(_ base: UInt64) -> Bool { Crucible.readWord(base + 40) & 1 != 0 }
    static func setCounting(_ base: UInt64, _ on: Bool) { Crucible.writeWord(base + 40, on ? 1 : 0) }
    private static let told: UInt64 = 2

    /// Whether a handle of `kind` with `rights` is one of its object's references (design 01 section 5): the object ends when the last is closed,
    /// in whatever domain, and outlives the domain that made it while another holds one. Memory, Signal, Wait_Set and Doorbell count every handle.
    /// An Endpoint counts the handles that can receive (REPLY): when the last is gone nobody can serve it, so it ends and its callers, and every
    /// handle and badge that can only call it, are told `Revoked`. The other kinds end with something else: a Domain with its last thread, its
    /// killer or its parent, a Thread when it exits or is killed (`living`); a Sched_Context with the domain that made it; a Lease with its maker's domain and a Window, Line,
    /// Stream or Trap with its lease (design 05).
    static func counts(_ kind: Kind, _ rights: Rights) -> Bool {
        switch kind {
        case .memory, .signal, .waitSet, .doorbell: return true
        case .endpoint: return rights.contains(Rights.reply)
        default: return false
        }
    }

    /// The kinds whose objects have a life of their own, which no handle's closing ends. Their handles are counted too, so that the slot of one
    /// that has ended goes with the last handle, and not only with the domain that made it: a program that starts others for as long as it
    /// runs would fill the arenas with the ended ones.
    static func living(_ kind: Kind) -> Bool { kind == .domain || kind == .thread }
    private static func over(_ kind: Kind, _ data: UInt64) -> Bool { kind == .domain ? Domain.state(data) >= 2 : Thread.state(data) == .exited }

    /// Whether some handle of the kind counts (the reap leaves an object of such a kind to its count).
    static func countedKind(_ kind: Kind) -> Bool { kind == .memory || kind == .signal || kind == .waitSet || kind == .doorbell || kind == .endpoint }

    /// Puts a capability in the table. `nil` when the table is full, or when it needs a chunk and no frame is free.
    static func install(_ base: UInt64, kind: Kind, index: UInt64, objectGeneration: UInt64, rights: Rights, extra: UInt64 = 0) -> Handle? {
        if kind == .badge, !Ipc.badgeRef(index: index, generation: objectGeneration, value: extra, made: true) { return nil }
        let counted = counting(base) && (counts(kind, rights) || living(kind))
        if counted, !Arena.retain(Kernel.arena(kind), index, generation: objectGeneration) { return nil }
        var i: UInt64
        var noFrame = false
        var spare: UInt64 = 0                                                         // a frame taken for a chunk, with the lock dropped
        lock(base)
        while true {
            let head = Crucible.readWord(base + wFreeHead * 8)
            if head != 0, capacity(base) != 0 {                                          // (0: shut)
                i = head - 1
                Crucible.writeWord(base + wFreeHead * 8, Crucible.readWord(slot(base, i) + 24))
                break
            }
            i = Crucible.readWord(base + wBump * 8)
            let c = (i + headerSlots) / chunkSlots
            if i < capacity(base), chunk(base, c) == 0 {                                // the bump is at a chunk not yet there
                if spare != 0 { Crucible.writeWord(base + (wChunks + c) * 8, spare); spare = 0 }
                else {
                    unlock(base)                                                          // no frame is taken under the table's lock
                    spare = FrameTable.alloc() ?? 0
                    lock(base)
                    if spare != 0 { continue }                                            // look again: another core may have added it
                    i = capacity(base); noFrame = true                                    // no frame: answered as a full table
                }
            }
            guard i < capacity(base) else {
                if !noFrame, capacity(base) != 0, Crucible.readWord(base + 40) == 1,             // counting, and not told of yet
                    Full.note(kind: .none, table: owner(base)) {
                    Crucible.writeWord(base + 40, Crucible.readWord(base + 40) | told)
                }
                unlock(base)
                if spare != 0 { FrameTable.free(spare) }
                if kind == .badge { _ = Ipc.badgeRef(index: index, generation: objectGeneration, value: extra, made: false) }
                if counted { Arena.unretain(Kernel.arena(kind), index, generation: objectGeneration) }
                return nil
            }
            Crucible.writeWord(base + wBump * 8, i + 1)
            Crucible.writeWord(slot(base, i), 1)                                      // a fresh slot: generation 1, empty
            break
        }
        let s = slot(base, i)
        let gen = generation(Crucible.readWord(s))
        Crucible.writeWord(s, gen | UInt64(kind.rawValue) << 40)
        Crucible.writeWord(s + 8, UInt64(rights.bits) | index << 32)
        Crucible.writeWord(s + 16, objectGeneration)
        Crucible.writeWord(s + 24, extra)                                               // word 3 is free while the slot is full
        Crucible.writeWord(base + wUsed * 8, used(base) + 1)
        if Crucible.readWord(base + 40) & told != 0, used(base) <= capacity(base) - capacity(base) / 8 { Crucible.writeWord(base + 40, Crucible.readWord(base + 40) & ~told) }
        unlock(base)
        if spare != 0 { FrameTable.free(spare) }                                       // another core added the chunk, or freed a slot, meanwhile
        return Handle(slot: i, generation: gen)
    }

    /// `resolve` is `lookup` with the pin: the object must be alive at the generation the slot names (`Revoked` otherwise).
    /// The caller unpins when its step is done. `arena` is the base of the arena of the handle's kind.
    static func resolve(_ base: UInt64, _ h: Handle, kind: Kind, need: Rights, arena: (Kind) -> UInt64) -> (Status, Entry?) {
        switch find(base, h, kind: kind, need: need) {
        case .status(let s): return (s, nil)
        case .entry(let e):
            switch Arena.pin(arena(e.kind), e.index, generation: e.objectGeneration) {
            case .pinned: return (.ok, e)
            case .gone: return (.revoked, nil)
            case .limit: return (.limit, nil)
            }
        }
    }

    // MARK: the calls

    /// cap_close: the slot is emptied and its generation moves on. No pin: the object may be dead already.
    static func close(_ base: UInt64, _ h: Handle) -> Status {
        lock(base)
        let e: Entry
        switch findLocked(base, h, kind: nil, need: Rights(bits: 0)) {
        case .status(let s): unlock(base); return s
        case .entry(let found): e = found
        }
        let s = slot(base, h.slot)
        let next = h.generation + 1
        Crucible.writeWord(s, next)                                                   // kind 0: empty
        Crucible.writeWord(base + wUsed * 8, used(base) - 1)
        if next < Handle.maxGeneration {                                              // else retired: never on the free list
            Crucible.writeWord(s + 24, Crucible.readWord(base + wFreeHead * 8))
            Crucible.writeWord(base + wFreeHead * 8, h.slot + 1)
        }
        unlock(base)
        if e.kind == .badge { _ = Ipc.badgeRef(index: e.index, generation: e.objectGeneration, value: e.extra, made: false) }
        if counting(base), counts(e.kind, e.rights) { Arena.release(Kernel.arena(e.kind), e.index, generation: e.objectGeneration) }   // the last handle ends the object
        else if counting(base), living(e.kind) { Arena.releaseLiving(Kernel.arena(e.kind), e.index, generation: e.objectGeneration, over: { over(e.kind, $0) }) }
        return .ok
    }

    /// cap_attenuate: the slot keeps only the rights in `keep`, which must be a subset of its rights (`NoRights`) and name no
    /// right the kind lacks (`Invalid`). A handle that stops counting (an Endpoint's that drops REPLY) gives its reference back.
    static func attenuate(_ base: UInt64, _ h: Handle, keep: Rights) -> Status {
        guard keep.bits & ~knownRights == 0 else { return .invalid }
        lock(base)
        switch findLocked(base, h, kind: nil, need: Rights(bits: 0)) {
        case .status(let s): unlock(base); return s
        case .entry(let e):
            if !e.rights.contains(keep) { unlock(base); return .noRights }
            let s = slot(base, h.slot)
            Crucible.writeWord(s + 8, UInt64(keep.bits) | e.index << 32)
            unlock(base)
            if counting(base), counts(e.kind, e.rights), !counts(e.kind, keep) { Arena.release(Kernel.arena(e.kind), e.index, generation: e.objectGeneration) }
            return .ok
        }
    }

    /// cap_copy: a new handle for the same object with `rights` (a subset), when the source has GRANT. The object must be alive.
    static func copy(_ base: UInt64, _ h: Handle, rights: Rights, into dest: UInt64? = nil, arena: (Kind) -> UInt64) -> (Status, Handle?) {
        guard rights.bits & ~knownRights == 0 else { return (.invalid, nil) }
        let (st, entry) = resolve(base, h, kind: kindOf(base, h), need: .grant, arena: arena)
        guard st == .ok, let e = entry else { return (st, nil) }
        defer { Arena.unpin(arena(e.kind), e.index) }
        guard e.rights.contains(rights) else { return (.noRights, nil) }
        guard let n = install(dest ?? base, kind: e.kind, index: e.index, objectGeneration: e.objectGeneration, rights: rights, extra: e.extra) else { return (.noMemory, nil) }
        return (.ok, n)
    }

    /// cap_info: the handle's kind and rights.
    static func info(_ base: UInt64, _ h: Handle) -> (Status, Kind, Rights) {
        switch find(base, h, kind: nil, need: Rights(bits: 0)) {
        case .status(let s): return (s, .none, Rights(bits: 0))
        case .entry(let e): return (.ok, e.kind, e.rights)
        }
    }

    /// The kind a handle's slot holds, for a call that does not know it (the caller still checks the handle in `find`).
    private static func kindOf(_ base: UInt64, _ h: Handle) -> Kind {
        lock(base); defer { unlock(base) }                                           // the bump and the chunk's address are read together
        guard h.slot < bumped(base) else { return .none }
        return Kind(rawValue: kind(Crucible.readWord(slot(base, h.slot)))) ?? .none
    }
}
