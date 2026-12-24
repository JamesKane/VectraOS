// [BM] Pins and two-part destroy (design/01 §3, K.47), for ONE slot, two ways:
//   CountedSlot: the reference version. try_pin is an optimistic AMO, no lock.
//   LockedSlot:  the single object lock (07 §5.2), pins counted under it.
// Both keep the contract: destroy first moves the generation on and stops new pins, then
// frees the slot only when the pins are gone (part 2 runs from the LAST unpin, or from
// destroy itself if there is none), and part 2 drains the wait queue.
//
// ONE STATE WORD, found by S2: [ generation | dead | pins ]. A first design kept the
// generation in a word of its own and reset a `claim` flag on create; the checker found that
// a late, rejected pin's unpin could decide "last pin of a dead object" about incarnation A,
// then take the claim AFTER the owner had created B and reset it, and free the live B. Now
// destroy sets `dead` and bumps the generation in ONE atomic add, try_pin reads both in one
// atomic add, and part 2 is claimed with the dead incarnation's generation as a tag that
// create never resets. A second finding (two deaths of one slot): the tag must be claimed with
// an atomic MAX, not an equality test, or a stale unpinner's older tag wins after a newer
// death. `Flaws.untaggedClaim` and `Flaws.equalityClaim` keep the two broken designs as regressions.
//
// MEMORY ORDERS (Q14). try_pin: acquire (the object's contents were written before the
// release that made it alive); unpin and destroy: acquire-release (the last unpin must see
// every reader's work before part 2 scrubs the memory); create: release (it publishes the
// new contents). Under the lock, the lock's acquire/release does it and the words are relaxed.
// The checker shows the first and last (a reader of a reused slot sees the new contents) and
// CANNOT show that unpin's release is needed (a reader's load before its own unpin: load
// buffering, the S1 gap). Keep it.
//
// `Flaws` are the deliberate breaks S2 must catch; the shipped policy is `SoundPins`.

#if canImport(AthRing)
import AthRing
#endif

public enum SlotWord {
    public static var state: Int { 0 }     // generation (47) | dead (1) | pins (16): D8; the widths are the Flaws' (a model narrows the pin field)
    public static var data: Int { 8 }      // the object's contents (stands for its memory)
    public static var free: Int { 16 }     // 1: the slot may be reused
    public static var claim: Int { 24 }    // the generation whose part 2 has been taken
    public static var waiters: Int { 32 }  // threads queued on the object
    public static var lock: Int { 40 }     // LockedSlot's object lock
    public static var size: Int { 64 }
    public static var poison: UInt64 { 0xdead }
    /// Doorbells part 2 rings.
    public static var wakeWaiters: Int { 0 }
    public static var slotFree: Int { 1 }
}

public protocol Flaws {
    /// try_pin checks generation and liveness BEFORE counting the pin (check, then act).
    static var checkBeforePin: Bool { get }
    /// destroy runs part 2 at once, whatever the pins.
    static var freeAtKill: Bool { get }
    /// the wait queue is drained by part 1 instead of part 2.
    static var drainAtKill: Bool { get }
    /// The deliberate flaw: the object's part 2 (`scrub`) runs at kill, while pinned steps may still read the object.
    static var scrubAtKill: Bool { get }
    /// the last unpin of a dead object forgets part 2: the slot leaks.
    static var leakAtLastUnpin: Bool { get }
    /// LockedSlot: pins are not counted ("the lock is the pin", kept past the unlock).
    static var uncountedPins: Bool { get }
    /// The first design: part 2 is claimed with a plain flag that create resets.
    static var untaggedClaim: Bool { get }
    /// The second design: the claim is a tag compared for EQUALITY (`exchange(claim, tag) != tag`),
    /// so a stale unpinner's older tag still wins after a newer death has claimed.
    static var equalityClaim: Bool { get }
    /// D8: the pin field's width in bits (the generation takes the rest, less the dead bit). 16 in the kernel; a model narrows it so an overflow is reachable.
    static var pinBits: UInt64 { get }
    /// D8: how far below the field's end a pin is refused (`Limit`): the pins other cores may have added and not yet undone.
    static var pinHeadroom: UInt64 { get }
    /// D8: the last generation a slot may reach; a slot that reaches it is retired, never reused or wrapped.
    static var generationMax: UInt64 { get }
    /// The overflow guard is missing: a pin is counted whatever the count, and a carry out of the field sets *dead*.
    static var noPinGuard: Bool { get }
    /// A slot at the maximum generation is reused (and so wraps).
    static var neverRetires: Bool { get }
}
extension Flaws {
    public static var checkBeforePin: Bool { false }
    public static var freeAtKill: Bool { false }
    public static var drainAtKill: Bool { false }
    public static var scrubAtKill: Bool { false }
    public static var leakAtLastUnpin: Bool { false }
    public static var uncountedPins: Bool { false }
    public static var untaggedClaim: Bool { false }
    public static var equalityClaim: Bool { false }
    public static var pinBits: UInt64 { 16 }
    public static var pinHeadroom: UInt64 { 1025 }              // boot checks cores x P + 2 x cores + 1 < 2^16 (D8)
    public static var generationMax: UInt64 { (1 << 47) - 1 }
    public static var noPinGuard: Bool { false }
    public static var neverRetires: Bool { false }
    public static var dead: UInt64 { 1 << pinBits }
    public static var genOne: UInt64 { 1 << (pinBits + 1) }
    public static var pinMask: UInt64 { dead - 1 }
    /// A pin is refused when this many are already held.
    public static var pinLimit: UInt64 { pinMask - pinHeadroom }
    @inline(__always) public static func generation(_ state: UInt64) -> UInt64 { state >> (pinBits + 1) }
}

/// What `tryPin` found.
public enum PinResult { case pinned, gone, limit }
public enum SoundPins: Flaws {}

/// Under the object lock the lock orders everything, so its words are relaxed.
@inline(__always) func ord(_ o: Order, _ locked: Bool) -> Order { locked ? .relaxed : o }

/// Part 2 of destroy: no pin remains. Taken once per death, by tag. Drains the wait queue,
/// poisons the object's memory (the witness), then frees the slot and tells the owner.
@inline(__always)
func reclaim<W: World, F: Flaws>(_: W.Type, _: F.Type, _ s: UnsafeMutableRawPointer, tag: UInt64, locked: Bool) {
    if F.untaggedClaim {
        guard unsafe W.exchange(s + SlotWord.claim, 1, ord(.acqRel, locked)) == 0 else { return }
    } else if F.equalityClaim {
        guard unsafe W.exchange(s + SlotWord.claim, tag, ord(.acqRel, locked)) != tag else { return }
    } else {
        // Monotonic: a death's tag is above every earlier one, so the claim is won iff it was
        // below this tag. A stale unpinner's older tag finds a higher claim and loses.
        guard unsafe W.fetchMax(s + SlotWord.claim, tag, ord(.acqRel, locked)) < tag else { return }
    }
    if !F.drainAtKill { unsafe drain(W.self, s) }
    if !F.scrubAtKill { unsafe W.scrub(s) }
    unsafe W.store(s + SlotWord.data, SlotWord.poison, .relaxed)
    // D8: a slot whose generation reached its maximum is RETIRED: never marked free, so never reused and never wrapped.
    if !F.neverRetires, tag >= F.generationMax { return }
    unsafe W.store(s + SlotWord.free, 1, ord(.release, locked))
    W.signal(SlotWord.slotFree)
}

@inline(__always)
func drain<W: World>(_: W.Type, _ s: UnsafeMutableRawPointer) {
    if unsafe W.load(s + SlotWord.waiters, .relaxed) > 0 { W.signal(SlotWord.wakeWaiters) }
}

/// What the two versions share once they hold the right to touch the state word.
enum Core<W: World, F: Flaws> {
    @inline(__always)
    static func unpin(_ s: UnsafeMutableRawPointer, locked: Bool) {
        let old = unsafe W.fetchAdd(s + SlotWord.state, UInt64.max, ord(.acqRel, locked))  // -1
        if old & F.dead != 0, old & F.pinMask == 1, !F.leakAtLastUnpin {
            unsafe reclaim(W.self, F.self, s, tag: F.generation(old), locked: locked)
        }
    }

    @inline(__always)
    static func kill(_ s: UnsafeMutableRawPointer, locked: Bool) {
        // Part 1, one atomic step: the generation moves on and new pins stop.
        let old = unsafe W.fetchAdd(s + SlotWord.state, F.dead &+ F.genOne, ord(.acqRel, locked))
        if F.drainAtKill { unsafe drain(W.self, s) }
        if F.scrubAtKill { unsafe W.scrub(s) }
        if old & F.pinMask == 0 || F.freeAtKill {
            unsafe reclaim(W.self, F.self, s, tag: F.generation(old) &+ 1, locked: locked)
        }
    }

    @inline(__always)
    static func create(_ s: UnsafeMutableRawPointer, data: UInt64, locked: Bool) -> UInt64 {
        unsafe W.store(s + SlotWord.data, data, .relaxed)
        // Clear the dead mark by adding its negation, leaving any pin a late, rejected
        // try_pin has counted for itself. A release: it publishes the contents above. The
        // generation stays: it is the dead one's, moved on by kill, so every handle to the
        // old object is already stale.
        let old = unsafe W.fetchAdd(s + SlotWord.state, 0 &- F.dead, ord(.release, locked))
        if F.untaggedClaim { unsafe W.store(s + SlotWord.claim, 0, .relaxed) }
        unsafe W.store(s + SlotWord.free, 0, .relaxed)
        return F.generation(old)
    }
}

public enum CountedSlot<W: World, F: Flaws> {
    /// Takes a pin on the object named by `gen`. False: it is gone (Revoked), or the pin count is at its limit (see `tryPinResult`).
    public static func tryPin(_ s: UnsafeMutableRawPointer, gen: UInt64) -> Bool { unsafe tryPinResult(s, gen: gen) == .pinned }

    public static func tryPinResult(_ s: UnsafeMutableRawPointer, gen: UInt64) -> PinResult {
        if F.checkBeforePin {
            let seen = unsafe W.load(s + SlotWord.state, .acquire)
            guard F.generation(seen) == gen, seen & F.dead == 0 else { return .gone }
            _ = unsafe W.fetchAdd(s + SlotWord.state, 1, .acquire)
            return .pinned
        }
        // Count first, and read what was there in the same step: a pin that finds the object
        // dead, or another generation (the slot was reused), gives itself back.
        let r = unsafe countPin(s, gen: gen)
        if r != .pinned { unsafe Core<W, F>.unpin(s, locked: false) }
        return r
    }

    /// The first half of `tryPinResult`: the pin stays counted whatever the answer, and the caller gives it back with `unpin` in every case. A
    /// refused pin's giving back can be the last one of a dead object, which runs part 2 there: a caller holding a lock part 2 takes pins this
    /// way, and unpins once it has dropped the lock.
    public static func countPin(_ s: UnsafeMutableRawPointer, gen: UInt64) -> PinResult {
        let old = unsafe W.fetchAdd(s + SlotWord.state, 1, .acquire)
        // D8: the count is guarded in release builds too. A carry out of the field would set *dead*, and another core's unpin would then
        // run part 2 on a live object. Refuse (`Limit`) and give the count back; the headroom covers the pins other cores have added.
        if !F.noPinGuard, old & F.pinMask >= F.pinLimit { return .limit }
        return old & F.dead == 0 && F.generation(old) == gen ? .pinned : .gone
    }

    public static func unpin(_ s: UnsafeMutableRawPointer) { unsafe Core<W, F>.unpin(s, locked: false) }
    /// Part 1, unguarded: the caller is the object's one destroyer. A second part 1 of one death adds `dead` to a word that has it, which
    /// carries into the generation and CLEARS dead; on a slot part 2 already freed, it then runs part 2 again on the poisoned data word.
    public static func kill(_ s: UnsafeMutableRawPointer) { unsafe Core<W, F>.kill(s, locked: false) }
    /// Part 1 of the object `gen` names, once: false (nothing done) if it is already dead or the slot holds another generation. Two
    /// destroyers of one object on two cores (a last handle's close, and a reaper's sweep that saw the slot in use) find one winner. The
    /// check and the kill hold the slot's lock word; pins, unpins and create never take it, so they stay one AMO each.
    public static func kill(_ s: UnsafeMutableRawPointer, gen: UInt64) -> Bool {
        unsafe W.lock(s + SlotWord.lock)
        let seen = unsafe W.load(s + SlotWord.state, .relaxed)
        guard seen & F.dead == 0, F.generation(seen) == gen else { unsafe W.unlock(s + SlotWord.lock); return false }
        let old = unsafe W.fetchAdd(s + SlotWord.state, F.dead &+ F.genOne, .acqRel)
        unsafe W.unlock(s + SlotWord.lock)
        if old & F.pinMask == 0 { unsafe reclaim(W.self, F.self, s, tag: F.generation(old) &+ 1, locked: false) }
        return true
    }
    public static func create(_ s: UnsafeMutableRawPointer, data: UInt64) -> UInt64 {
        unsafe Core<W, F>.create(s, data: data, locked: false)
    }
}

public enum LockedSlot<W: World, F: Flaws> {
    public static func tryPin(_ s: UnsafeMutableRawPointer, gen: UInt64) -> Bool { unsafe tryPinResult(s, gen: gen) == .pinned }

    public static func tryPinResult(_ s: UnsafeMutableRawPointer, gen: UInt64) -> PinResult {
        unsafe W.lock(s + SlotWord.lock)
        defer { unsafe W.unlock(s + SlotWord.lock) }
        let seen = unsafe W.load(s + SlotWord.state, .relaxed)
        guard F.generation(seen) == gen, seen & F.dead == 0 else { return .gone }
        if !F.noPinGuard, seen & F.pinMask >= F.pinLimit { return .limit }   // under the lock nothing is in flight
        if !F.uncountedPins { _ = unsafe W.fetchAdd(s + SlotWord.state, 1, .relaxed) }
        return .pinned
    }

    public static func unpin(_ s: UnsafeMutableRawPointer) {
        unsafe W.lock(s + SlotWord.lock)
        defer { unsafe W.unlock(s + SlotWord.lock) }
        if F.uncountedPins { return }
        unsafe Core<W, F>.unpin(s, locked: true)
    }

    public static func kill(_ s: UnsafeMutableRawPointer) {
        unsafe W.lock(s + SlotWord.lock)
        defer { unsafe W.unlock(s + SlotWord.lock) }
        unsafe Core<W, F>.kill(s, locked: true)
    }

    public static func create(_ s: UnsafeMutableRawPointer, data: UInt64) -> UInt64 {
        unsafe W.lock(s + SlotWord.lock)
        defer { unsafe W.unlock(s + SlotWord.lock) }
        return unsafe Core<W, F>.create(s, data: data, locked: true)
    }
}
