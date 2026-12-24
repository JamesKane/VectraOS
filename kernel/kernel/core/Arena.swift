// [BM] An object arena (design 01 §1, §3; 07 §4): a boot-sized array of 64-byte slots of one kind, each slot the state word
// and the words of lib/object (`SlotWord`), run by `CountedSlot`, the code S2 checks. Generations are D8's: 47 bits, a slot
// that reaches the last one is retired. The arena lives in memory the caller gives it (frames from the frame table).
//
// A slot starts free, dead, at generation 0. `allocate` claims a free slot with one exchange (so two cores cannot claim one),
// and `create` hands out its generation; `destroy` is part 1 of the two-part destroy, and part 2 (the last unpin, or destroy
// itself) frees the slot again.
//
// After the slots comes a bit for each: set from just before an object is made in it until its part 2 (`CoreWorld.scrub`), so that a search for a free
// slot, and a walk over the objects (`next`), read a word for every 64 slots and not every slot. The slot's own `free` word still decides who gets
// it: a bit is set by the one that claimed the slot, and cleared by the one that ends the object, before the slot can be claimed again, so each
// change is one atomic add. The search starts at a rotating hint. A slot's kind word says where its bit is, for
// `left`: the kind in bits 0 to 7, the hold (below) bit 8, the bit's number in its word 9 to 14, and that word's address / 8 from bit 15 up.

enum Arena {
    typealias Pins = CountedSlot<CoreWorld, SoundPins>
    static let slotBytes = UInt64(SlotWord.size)
    static let headerBytes: UInt64 = 64
    private static let wCapacity: UInt64 = 0, wKind: UInt64 = 1, wHint: UInt64 = 2, wMagic: UInt64 = 3
    private static let wTold: UInt64 = 4, wFrames: UInt64 = 5             // its being full has been told of (`Full`); the frames it was made in
    static let magic: UInt64 = 0x4152_454e_4100_0001

    /// Lays an arena out in `bytes` at `base` (64-byte aligned). Returns its capacity, or `nil` if not even one slot fits.
    static func format(at base: UInt64, bytes: UInt64, kind: Kind) -> UInt64? {
        guard base & 63 == 0, bytes >= Self.bytes(slots: 1) else { return nil }
        let lines = bytes / slotBytes - 1, capacity = lines - (lines + 512) / 513          // a line of bits for every 512 slots
        Crucible.writeWord(base + wCapacity * 8, capacity); Crucible.writeWord(base + wKind * 8, UInt64(kind.rawValue))
        Crucible.writeWord(base + wHint * 8, 0); Crucible.writeWord(base + wMagic * 8, magic)
        Crucible.writeWord(base + wTold * 8, 0); Crucible.writeWord(base + wFrames * 8, (bytes + 4095) / 4096)
        var i: UInt64 = 0
        while i < capacity {
            let s = slot(base, i)
            Crucible.writeWord(s + UInt64(SlotWord.state), SoundPins.dead)      // generation 0, dead, no pins: a free slot
            Crucible.writeWord(s + UInt64(SlotWord.data), 0)
            Crucible.writeWord(s + UInt64(SlotWord.free), 1)
            Crucible.writeWord(s + UInt64(SlotWord.claim), 0)
            Crucible.writeWord(s + UInt64(SlotWord.waiters), 0)
            Crucible.writeWord(s + UInt64(SlotWord.lock), 0)
            Crucible.writeWord(s + UInt64(CoreWorld.kindWord), UInt64(kind.rawValue) | (i & 63) << 9 | ((bits(base, capacity) + i / 64 * 8) >> 3) << 15)
            i += 1
        }
        var w: UInt64 = 0
        while w < words(capacity) { Crucible.writeWord(bits(base, capacity) + w * 8, 0); w += 1 }
        if capacity & 63 != 0 { Crucible.writeWord(bits(base, capacity) + (w - 1) * 8, ~0 << (capacity & 63)) }      // no slots there: taken
        return capacity
    }

    /// How many frames the arena spans.
    static func frames(_ base: UInt64) -> UInt64 { Crucible.readWord(base + wFrames * 8) }
    /// The bytes an arena of `slots` slots takes.
    static func bytes(slots: UInt64) -> UInt64 { headerBytes + slots * slotBytes + (slots + 511) / 512 * 64 }

    private static func words(_ capacity: UInt64) -> UInt64 { (capacity + 63) / 64 }
    private static func bits(_ base: UInt64, _ capacity: UInt64) -> UInt64 { base + headerBytes + capacity * slotBytes }
    private static func taken(_ base: UInt64, _ capacity: UInt64, _ word: UInt64) -> UInt64 {
        unsafe NativeWorld.load(Crucible.pointer(bits(base, capacity) + word * 8), .seqCst)
    }

    /// The first slot from `from` on that holds an object, or had one that is not over yet; `nil` past the last. It may be over by the time it is
    /// looked at. An object that is made meanwhile may be missed, as in a walk over the slots themselves.
    static func next(_ base: UInt64, _ from: UInt64) -> UInt64? {
        let cap = capacity(base)
        guard from < cap else { return nil }
        var w = from / 64, set = taken(base, cap, w) & ~0 << (from & 63)
        while set == 0 {
            w += 1
            guard w < words(cap) else { return nil }
            set = taken(base, cap, w)
        }
        let i = w * 64 + UInt64(set.trailingZeroBitCount)
        return i < cap ? i : nil
    }

    /// The slots that are not taken.
    static func room(_ base: UInt64) -> UInt64 {
        let cap = capacity(base)
        var w: UInt64 = 0, n: UInt64 = 0
        while w < words(cap) { n += UInt64((~taken(base, cap, w)).nonzeroBitCount); w += 1 }
        return n
    }

    /// The object in the slot whose kind word is `k` is over (`CoreWorld.scrub`, once an object, before the slot is free): its bit goes.
    static func left(_ k: UInt64) { _ = unsafe NativeWorld.fetchAdd(Crucible.pointer((k >> 15) << 3), 0 &- 1 << (k >> 9 & 63), .acqRel) }
    /// The word of a slot that names the domain that made the object (its arena index + 1; 0 none): a kill destroys what a domain made.
    static let ownerOffset: UInt64 = 56
    static func owner(_ base: UInt64, _ index: UInt64) -> UInt64 { Crucible.readWord(slot(base, index) + ownerOffset) & 0xffff_ffff }

    /// A kernel tag in the owner word's high half, for kinds that do not count their handles: a window, line or stream holds its lease's index + 1,
    /// and a lease holds its state (LeaseEnd.swift), which only `raiseTag` moves. Set once, right after `allocate`.
    static func tag(_ base: UInt64, _ index: UInt64) -> UInt64 { Crucible.readWord(slot(base, index) + ownerOffset) >> 32 }
    static func setTag(_ base: UInt64, _ index: UInt64, _ value: UInt64) {
        _ = unsafe NativeWorld.fetchAdd(ptr(base, index) + Int(ownerOffset), (value &- tag(base, index)) << 32, .acqRel)
    }

    /// Raises the tag to `value` if it is less, in one step (two cores may both mean to); what it was.
    static func raiseTag(_ base: UInt64, _ index: UInt64, to value: UInt64) -> UInt64 {
        let word = unsafe ptr(base, index) + Int(ownerOffset)
        return unsafe NativeWorld.fetchMax(word, value << 32 | owner(base, index), .seqCst) >> 32
    }

    // The handle count lives in the owner word's high half (the owner needs 32 bits at most): an object whose kind counts its handles dies at
    // the last one (design 01 section 5). `retain` is a new handle; `release` the closing of one, which destroys the object at zero.
    // Nothing else holds the count: the kernel's own references (Log) take one with `retain`.
    private static let one: UInt64 = 1 << 32
    static func retain(_ base: UInt64, _ index: UInt64, generation: UInt64) -> Bool {
        guard case .pinned = pin(base, index, generation: generation) else { return false }
        _ = unsafe NativeWorld.fetchAdd(ptr(base, index) + Int(ownerOffset), one, .acqRel)
        unpin(base, index)
        return true
    }
    /// Takes back a `retain` whose handle was not made.
    static func unretain(_ base: UInt64, _ index: UInt64, generation: UInt64) {
        guard case .pinned = pin(base, index, generation: generation) else { return }
        _ = unsafe NativeWorld.fetchAdd(ptr(base, index) + Int(ownerOffset), 0 &- one, .acqRel)
        unpin(base, index)
    }
    static func release(_ base: UInt64, _ index: UInt64, generation: UInt64) {
        guard case .pinned = pin(base, index, generation: generation) else { return }
        let old = unsafe NativeWorld.fetchAdd(ptr(base, index) + Int(ownerOffset), 0 &- one, .acqRel)
        if old >> 32 == 1 { destroy(base, index, generation: generation) }
        unpin(base, index)
    }
    /// The closing of a handle to an object that lives by itself, a Domain or a Thread: its last handle does not end it, but if its life is
    /// `over` already the slot goes now. Otherwise the end of its life finds no handle left (`endUnheld`). Each side stores and then reads what
    /// the other stores, sequentially consistent, so one of the two sees both; if both do, the second destroy does nothing. The pairs: here the count, then the state (`Domain.state`,
    /// `Thread.state`); there the state (`Domain.reap`'s claim, `Thread.setState`), then the count (`endUnheld`). The model checker
    /// (lib/check) has no read-modify-write with an order, so the orders are argued here; the host tests run the two sides on two threads.
    static func releaseLiving(_ base: UInt64, _ index: UInt64, generation: UInt64, over: (UInt64) -> Bool) {
        guard case .pinned = pin(base, index, generation: generation) else { return }
        let old = unsafe NativeWorld.fetchAdd(ptr(base, index) + Int(ownerOffset), 0 &- one, .seqCst)
        if old >> 32 == 1, over(data(base, index)) { destroy(base, index, generation: generation) }
        unpin(base, index)
    }
    /// The life of a Domain or a Thread is over (its state says so): with no handle left nothing can name it again, so its slot goes. The caller
    /// still has the life's hold, which keeps the record until it gives that up.
    /// `d` is its record: a slot that holds another's is left (the record of a thread that ends before `setSelf` does not know its slot yet).
    static func endUnheld(_ base: UInt64, _ index: UInt64, data d: UInt64) {
        guard let g = liveGeneration(base, index), data(base, index) == d, unsafe NativeWorld.load(ptr(base, index) + Int(ownerOffset), .seqCst) >> 32 == 0 else { return }
        destroy(base, index, generation: g)
    }

    /// The handles counted on the object (0 for a kind that does not count, or an object no counted table holds).
    static func handles(_ base: UInt64, _ index: UInt64) -> UInt64 {
        unsafe NativeWorld.load(ptr(base, index) + Int(ownerOffset), .acquire) >> 32
    }
    static func capacity(_ base: UInt64) -> UInt64 { Crucible.readWord(base + wCapacity * 8) }
    static func slot(_ base: UInt64, _ index: UInt64) -> UInt64 { base + headerBytes + index * slotBytes }
    private static func ptr(_ base: UInt64, _ index: UInt64) -> UnsafeMutableRawPointer { unsafe Crucible.pointer(slot(base, index)) }

    /// Claims a free slot and makes the object: returns its index and generation, or `nil` when the arena is full.
    static func allocate(_ base: UInt64, data: UInt64, owner: UInt64 = 0) -> (index: UInt64, generation: UInt64)? {
        let cap = capacity(base), all = words(cap), start = Crucible.readWord(base + wHint * 8)
        var n: UInt64 = 0
        while n <= all {                                                               // the hint's word twice: from the hint on, and last what is before it
            let w = (start / 64 + n) % all
            var open = ~taken(base, cap, w)
            if n == 0 { open &= ~0 << (start & 63) }
            while open != 0 {
                let i = w * 64 + UInt64(open.trailingZeroBitCount), p = unsafe ptr(base, i)
                open &= open - 1
                guard unsafe NativeWorld.load(p + SlotWord.free, .relaxed) == 1,
                      unsafe NativeWorld.exchange(p + SlotWord.free, 0, .acqRel) == 1 else { continue }          // one claimer wins
                _ = unsafe NativeWorld.fetchAdd(Crucible.pointer(bits(base, cap) + w * 8), 1 << (i & 63), .seqCst)      // before the object is there: a walk finds it
                Crucible.writeWord(slot(base, i) + ownerOffset, owner)                     // before create publishes it: a sweep that sees the object alive sees its owner
                let g = unsafe Pins.create(p, data: data)
                Crucible.writeWord(base + wHint * 8, (i + 1) % cap)
                if Crucible.readWord(base + wTold * 8) != 0, room(base) >= cap / 8 { Crucible.writeWord(base + wTold * 8, 0) }
                return (i, g)
            }
            n += 1
        }
        if Crucible.readWord(base + wTold * 8) == 0, let k = Kind(rawValue: UInt32(truncatingIfNeeded: Crucible.readWord(base + wKind * 8))),
           Kernel.arena(k) == base, Full.note(kind: k) {                                 // not a test's own arena
            Crucible.writeWord(base + wTold * 8, 1)
        }
        return nil
    }

    /// Part 1 of destroy of the object `generation` names. The slot is freed by part 2 (here, or at the last unpin) unless its generation is
    /// the last: then it is retired. Once per object: a destroy of an object already dead, or of a slot since reused, does nothing (`false`),
    /// so two cores that both mean to end it (a last handle's close and a reaper's sweep) end it once.
    @discardableResult
    static func destroy(_ base: UInt64, _ index: UInt64, generation: UInt64) -> Bool {
        guard index < capacity(base) else { return false }
        return unsafe Pins.kill(ptr(base, index), gen: generation)
    }

    /// The generation of the object in slot `index` if it is alive (a sweep over an arena, which holds no handle, reads it first and destroys
    /// by it: the slot may die and be reused meanwhile, and then the destroy does nothing).
    static func liveGeneration(_ base: UInt64, _ index: UInt64) -> UInt64? {
        guard index < capacity(base) else { return nil }
        let st = unsafe NativeWorld.load(ptr(base, index) + SlotWord.state, .acquire)
        guard st & SoundPins.dead == 0 else { return nil }
        return SoundPins.generation(st)
    }

    /// The generation of the object in slot `index`, whether or not the slot was destroyed since, which moved the generation on. For a caller
    /// that knows the object still has the slot: a domain, about its own, which its life holds (`hold`).
    static func incarnation(_ base: UInt64, _ index: UInt64) -> UInt64 {
        let st = unsafe NativeWorld.load(ptr(base, index) + SlotWord.state, .acquire)
        return SoundPins.generation(st) &- (st & SoundPins.dead != 0 ? 1 : 0)
    }

    static func pin(_ base: UInt64, _ index: UInt64, generation: UInt64) -> PinResult {
        guard index < capacity(base) else { return .gone }
        return unsafe Pins.tryPinResult(ptr(base, index), gen: generation)
    }
    /// `pin`, but refused or not the count stays, for the caller to give back with `unpin` once it holds no lock the object's end may take
    /// (`CountedSlot.countPin`). The index is in range.
    static func countPin(_ base: UInt64, _ index: UInt64, generation: UInt64) -> PinResult { unsafe Pins.countPin(ptr(base, index), gen: generation) }
    static func unpin(_ base: UInt64, _ index: UInt64) { unsafe Pins.unpin(ptr(base, index)) }

    // A hold: the pin a Domain keeps on its own slot until its reap is done, and a Thread until it has ended, since both go on after their slot
    // is destroyed (the domain that made them ends first). It is marked in the slot (bit 8 of its kind word, under the slot's lock), so a
    // walk that must find every living domain or thread finds the destroyed ones too: a pin by generation refuses them, and a count seen on
    // a dead slot could be a refused pin's.
    private static let heldBit: UInt64 = 1 << 8
    private static func kindAddress(_ base: UInt64, _ index: UInt64) -> UInt64 { slot(base, index) + UInt64(CoreWorld.kindWord) }
    /// Takes the hold of an object just allocated. `false`: it is not alive.
    static func hold(_ base: UInt64, _ index: UInt64, generation: UInt64) -> Bool {
        guard case .pinned = pin(base, index, generation: generation) else { return false }
        let l = unsafe ptr(base, index) + SlotWord.lock, k = kindAddress(base, index)
        unsafe CoreWorld.lock(l)
        Crucible.writeWord(k, Crucible.readWord(k) | heldBit)
        unsafe CoreWorld.unlock(l)
        return true
    }
    /// Gives the hold of the object `data` back, if it has one: it may end here.
    static func endHold(_ base: UInt64, _ index: UInt64, data d: UInt64) {
        guard index < capacity(base) else { return }
        let l = unsafe ptr(base, index) + SlotWord.lock, k = kindAddress(base, index)
        unsafe CoreWorld.lock(l)
        let was = Crucible.readWord(k) & heldBit != 0 && data(base, index) == d
        if was { Crucible.writeWord(k, Crucible.readWord(k) & ~heldBit) }
        unsafe CoreWorld.unlock(l)
        if was { unpin(base, index) }
    }
    /// Pins slot `index` at whatever generation it holds, if its object is alive or held: a walk over an arena reads an object's record only
    /// under a pin, since another core may end the object and free its record meanwhile. The caller unpins.
    static func pinPresent(_ base: UInt64, _ index: UInt64) -> Bool {
        guard !isFree(base, index) else { return false }
        if let g = liveGeneration(base, index), case .pinned = pin(base, index, generation: g) { return true }
        let l = unsafe ptr(base, index) + SlotWord.lock
        unsafe CoreWorld.lock(l)
        let held = Crucible.readWord(kindAddress(base, index)) & heldBit != 0
        let r = held ? countPin(base, index, generation: 0) : .gone                       // the hold's own pin is counted until its mark is off
        unsafe CoreWorld.unlock(l)
        if held, r == .limit { unpin(base, index); return false }
        return held
    }

    /// The object's one data word (stands for its memory until the kinds have records of their own).
    static func data(_ base: UInt64, _ index: UInt64) -> UInt64 { Crucible.readWord(slot(base, index) + UInt64(SlotWord.data)) }
    static func isFree(_ base: UInt64, _ index: UInt64) -> Bool { Crucible.readWord(slot(base, index) + UInt64(SlotWord.free)) == 1 }
}
