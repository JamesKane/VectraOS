// [BM] Quarantine of a Direct stream's frames (design/05 §5 `[C]`), for ONE frame. Spike S6.
// A Direct driver is trusted with all of memory and nothing confines its device, so when the
// driver dies its device may still be writing the frames it was lent. They stay out of use
// until a stop of the device is proved to have COMPLETED AFTER the death.
//
// TWO WORDS (S6 found that one cannot do both jobs):
//   decide  [ ended | dead ]: ONLY to pick the winner between `end` and `death`. The loser also
//           adds its bit, so after both it says nothing about who won; nobody reads it but them.
//   proof   [ stops | quarantined ]: touched only by the death that WON (it adds `quarantined`,
//           after counting the frame in `lost`) and by proofs, so a frame that an end won never
//           shows `quarantined`. A proof's add returns `quarantined`, so it counts only for a
//           death that has happened; and it counts only if the stop was REQUESTED after that
//           death: the bus manager takes `beginStop` (a load of the proof word) BEFORE it asks
//           the device to stop, and the sample must show `quarantined`. (Found by S6: a stop
//           requested before the death but reported after it is not enough. The device handles
//           register writes in order, so it can acknowledge that stop and THEN apply the dead
//           driver's last programming, and write the frame again.)
//   end     (graceful: the driver quiesced its device first): add `ended` to decide; if the
//           death was first, the frame is quarantined, a proof frees it; else take the claim, free.
//   death   (the driver is gone): add `dead` to decide; if the end was first, nothing more;
//           else count the frame in `lost`, then mark it `quarantined`.
// Whoever completes the condition last takes the release claim (one exchange) and frees.
// The functions return true when the CALLER must free the frame to the pool.
//
// ORDERS: every read-modify-write is acq-rel. The device's last write precedes its
// acknowledgement, the bus manager reads the acknowledgement before it reports, the report's
// add releases, and the free comes after the claim's acquire: a chain the weak model walks.
//
// `QFlaws` are the deliberate breaks S6 must catch; the shipped policy is `SoundQuarantine`.

#if canImport(AthRing)
import AthRing
#endif
#if canImport(AthObject)
import AthObject
#endif

public enum QWord {
    public static var decide: Int { 0 }    // ended << 1 | dead: who won, end or death
    public static var proof: Int { 8 }     // stops << 1 | quarantined
    public static var claim: Int { 16 }    // 0: the frame has not been given back
    public static var size: Int { 24 }
    public static var dead: UInt64 { 1 }
    public static var ended: UInt64 { 2 }
    public static var quarantined: UInt64 { 1 }
    public static var stop: UInt64 { 2 }
    @inline(__always) public static func stops(_ proof: UInt64) -> UInt64 { proof >> 1 }
}

public protocol QFlaws {
    /// death frees the frame at once: no quarantine.
    static var freeAtDeath: Bool { get }
    /// a proof is a count that death consults, not ordered against it: a stop from before the
    /// death releases the frame.
    static var staleProofCounts: Bool { get }
    /// the proof ignores when its stop was requested: a stop already in flight at the death,
    /// reported after it, releases the frame (the rule the design first stated; found wrong by S6).
    static var proofIgnoresBegin: Bool { get }
    /// release without the claim: two proofs both free it.
    static var noClaim: Bool { get }
    /// death does not look at `ended`: the end and the death both act.
    static var deathIgnoresEnded: Bool { get }
}
extension QFlaws {
    public static var freeAtDeath: Bool { false }
    public static var staleProofCounts: Bool { false }
    public static var proofIgnoresBegin: Bool { false }
    public static var noClaim: Bool { false }
    public static var deathIgnoresEnded: Bool { false }
}
public enum SoundQuarantine: QFlaws {}

public enum Quarantine<W: World, F: QFlaws> {
    /// The one release: true for the single caller that must free the frame.
    @inline(__always) static func claim(_ f: UnsafeMutableRawPointer) -> Bool {
        if F.noClaim { return true }
        return unsafe W.exchange(f + QWord.claim, 1, .acqRel) == 0
    }

    /// The driver released the frame after stopping its device. True: free it now.
    public static func end(_ f: UnsafeMutableRawPointer) -> Bool {
        let old = unsafe W.fetchAdd(f + QWord.decide, QWord.ended, .acqRel)
        if old & QWord.dead != 0 { return false }      // the death won: it is quarantined, a proof frees it
        return unsafe claim(f)
    }

    /// The driver is gone. `lost` counts quarantined frames (reported to the owner). True: free it now.
    public static func death(_ f: UnsafeMutableRawPointer, lost: UnsafeMutableRawPointer) -> Bool {
        let old = unsafe W.fetchAdd(f + QWord.decide, QWord.dead, .acqRel)
        if old & QWord.ended != 0, !F.deathIgnoresEnded { return false }   // the end won
        unsafe _ = W.fetchAdd(lost, 1, .relaxed)       // counted BEFORE it can be released
        let before = unsafe W.fetchAdd(f + QWord.proof, QWord.quarantined, .acqRel)
        if F.freeAtDeath { return unsafe release(f, lost: lost) }
        if F.staleProofCounts, QWord.stops(before) != 0 { return unsafe release(f, lost: lost) }
        return false
    }

    /// The bus manager's first step, BEFORE it asks the device to stop: a sample of the frame.
    public static func beginStop(_ f: UnsafeMutableRawPointer) -> UInt64 { unsafe W.load(f + QWord.proof, .acquire) }

    /// A stop of the device completed; `begin` is `beginStop`'s sample from before it was requested.
    /// True: this proof freed the frame.
    public static func proof(_ f: UnsafeMutableRawPointer, begin: UInt64, lost: UnsafeMutableRawPointer) -> Bool {
        let old = unsafe W.fetchAdd(f + QWord.proof, QWord.stop, .acqRel)
        guard old & QWord.quarantined != 0 else { return false }                    // before the death, or an end won
        guard begin & QWord.quarantined != 0 || F.proofIgnoresBegin else { return false }  // the stop was already in flight at the death
        return unsafe release(f, lost: lost)
    }

    static func release(_ f: UnsafeMutableRawPointer, lost: UnsafeMutableRawPointer) -> Bool {
        guard unsafe claim(f) else { return false }
        unsafe _ = W.fetchAdd(lost, UInt64.max, .relaxed)   // one fewer lost
        return true
    }
}
