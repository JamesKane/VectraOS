// [BM] Supplies: K.50 (design/05 §1), generic over a world. Spike S8.
//
// SOURCE: the single-supply logic is copied from VectraOS `lib/supplylife/SupplyLife.swift` (D169) and changed:
//   - supplies depend on supplies (`link`); ending one ends its dependents FIRST (K.50), and a supply ended from two sides
//     (a diamond) is ended once: the second caller WAITS for the first (`end` is idempotent);
//   - a take is begun by one ender and WAITED OUT by every other: a window bound to two supplies that end at once is taken
//     by the first, and the second may not signal ENDED until the first's shootdown has finished (S8's open question 1);
//   - a Pinned supply (a bound object that cannot be forced: a foreign processor) ends Pinned, and so does every supply
//     that depends on it being on (its parent): the provider MUST NOT cut a Pinned one;
//   - object lifetimes (references, handle closes, devices sides) are dropped: D169's model covers them, S8 does not.
// Ordering of one supply's end:
//   1. the supply is `ending`: no more bindings or links; 2. its dependents are ended (a diamond's other parent may be
//   doing it: wait); 3. each bound object is told (`signalEnding`) and the ender waits for its holder to let go, or the
//   deadline (forced); 4. each object is revoked, then TAKEN (mapping out, translations shot down, on every core) by whoever
//   began it, and WAITED for by whoever did not; 5. only then `ended` (or `pinned`) is signalled and the provider may cut.
// BM regime (as lib/object): no ARC, no allocation, no existentials.

public enum SupplyState: Equatable { case live, ending, ended, pinned }
public enum SupplyBind: Equatable { case bound, badState, alreadyBound }
/// `end`'s result: `ended` (the provider may cut) or `pinned` (it MUST leave the supply on).
public enum SupplyOutcome: Equatable { case ended, pinned }

public protocol SupplyWorld {
    associatedtype Handle: Equatable

    // A supply: its lock guards its state, its bindings and its dependents.
    static func lock(_ supply: Handle)
    static func unlock(_ supply: Handle)
    static func state(_ supply: Handle) -> SupplyState
    static func setState(_ supply: Handle, _ state: SupplyState)
    static func bindingCount(_ supply: Handle) -> Int
    static func binding(_ supply: Handle, _ index: Int) -> Handle
    static func appendBinding(_ supply: Handle, _ object: Handle)
    static func dependentCount(_ supply: Handle) -> Int
    static func dependent(_ supply: Handle, _ index: Int) -> Handle
    static func appendDependent(_ supply: Handle, _ child: Handle)

    // A bound object.
    /// Not revoked: a supply it was bound to has not begun to end. (Only D169's refusal rule asks, the control F7.)
    static func usable(_ object: Handle) -> Bool
    /// Asserts SUPPLY_ENDING on the object.
    static func signalEnding(_ object: Handle)
    /// Its holder is done with it (no mapping, no pin).
    static func released(_ object: Handle) -> Bool
    /// Cannot be forced (a foreign processor): the supply ends Pinned.
    static func pinned(_ object: Handle) -> Bool
    /// From now on the object cannot be used: maps, faults and acks are refused.
    static func revoke(_ object: Handle)
    /// One caller gets true and takes the object (`takeAway`, then `finishTake`); the others get false and `awaitTaken`.
    static func beginTake(_ object: Handle) -> Bool
    /// The mapping out, and every core's translation shot down and waited for.
    static func takeAway(_ object: Handle)
    static func finishTake(_ object: Handle)
    /// Returns when `finishTake` has run.
    static func awaitTaken(_ object: Handle)
    /// Asserts SUPPLY_ENDED (or the pinned outcome) on the supply.
    static func signalFinished(_ supply: Handle)

    // Waiting.
    static func now() -> UInt64
    /// A value that changes when something the ender waits for may have: read BEFORE the conditions are.
    static func changeToken() -> Int64
    static func await(_ token: Int64, deadline: UInt64)
    static func forced(_ supply: Handle)

    // Broken variants for the check (S8's controls): the kernel's are false and compile away.
    static var signalsFinishedBeforeTake: Bool { get }     // F2
    static var takeSkipsWait: Bool { get }                 // F1
    static var skipsDependents: Bool { get }               // F3
    static var bindsOnEndingSupply: Bool { get }           // F4
    static var secondEnderDoesNotWait: Bool { get }        // F6
    static var bindRefusesRevokedObject: Bool { get }      // F7: D169's rule, the one S8 found wrong
}

extension SupplyWorld {
    public static var signalsFinishedBeforeTake: Bool { false }
    public static var takeSkipsWait: Bool { false }
    public static var skipsDependents: Bool { false }
    public static var bindsOnEndingSupply: Bool { false }
    public static var secondEnderDoesNotWait: Bool { false }
    public static var bindRefusesRevokedObject: Bool { false }
}

public enum Supplies<W: SupplyWorld> {
    /// supply_bind.
    public static func bind(_ supply: W.Handle, _ object: W.Handle) -> SupplyBind {
        W.lock(supply)
        defer { W.unlock(supply) }
        if !W.bindsOnEndingSupply, W.state(supply) != .live { return .badState }
        var i = 0
        let n = W.bindingCount(supply)
        while i < n { if W.binding(supply, i) == object { return .alreadyBound }; i += 1 }
        // FOUND BY S8: D169 refused a bind of a REVOKED object. The window is revoked the moment ANY of its supplies starts
        // ending, but it is not TAKEN until the shootdown finishes; a provider whose bind is refused then ends its own supply
        // with nothing bound, the end does not wait for the take, and the provider cuts under a live translation (a bus error).
        // So a revoked object still binds: the supply's end then waits for its take.
        if W.bindRefusesRevokedObject, !W.usable(object) { return .badState }
        W.appendBinding(supply, object)
        return .bound
    }

    /// `child` depends on `parent` (K.50: fixed when the child is made, so a cycle cannot be built). Refused once the parent
    /// has begun to end: the dependents the end sees are the dependents there will be.
    public static func link(_ parent: W.Handle, _ child: W.Handle) -> Bool {
        W.lock(parent)
        defer { W.unlock(parent) }
        guard W.state(parent) == .live else { return false }
        W.appendDependent(parent, child)
        return true
    }

    /// supply_end. Idempotent: the first caller does the work, the others wait for it and get its outcome.
    public static func end(_ supply: W.Handle, deadline: UInt64) -> SupplyOutcome {
        W.lock(supply)
        let first = W.state(supply) == .live
        if first { W.setState(supply, .ending) }
        W.unlock(supply)
        guard first else {
            if W.secondEnderDoesNotWait { return .ended }
            return awaitFinished(supply)
        }

        var pinnedBelow = false
        if !W.skipsDependents {
            var d = 0
            let nd = W.dependentCount(supply)             // the list is the ender's now: no more links
            while d < nd {
                if end(W.dependent(supply, d), deadline: deadline) == .pinned { pinnedBelow = true }
                d += 1
            }
        }

        let count = W.bindingCount(supply)                // likewise
        var pinnedHere = false
        var i = 0
        while i < count {
            let o = W.binding(supply, i)
            if W.pinned(o) { pinnedHere = true }
            W.signalEnding(o)
            i += 1
        }
        var forcedPath = false
        while true {
            let token = W.changeToken()
            var all = true
            i = 0
            while i < count {
                let o = W.binding(supply, i)
                if !W.pinned(o), !W.released(o) { all = false; break }
                i += 1
            }
            if all { break }
            if W.now() >= deadline { forcedPath = true; break }
            W.await(token, deadline: deadline)
        }
        if forcedPath { W.forced(supply) }

        let outcome: SupplyOutcome = pinnedHere || pinnedBelow ? .pinned : .ended
        if W.signalsFinishedBeforeTake { finish(supply, outcome) }
        i = 0
        while i < count { W.revoke(W.binding(supply, i)); i += 1 }
        i = 0
        while i < count {
            let o = W.binding(supply, i)
            if !W.pinned(o) {                              // a pinned object stays as it is: the supply is left on
                if W.beginTake(o) { W.takeAway(o); W.finishTake(o) }
                else if !W.takeSkipsWait { W.awaitTaken(o) }
            }
            i += 1
        }
        if !W.signalsFinishedBeforeTake { finish(supply, outcome) }
        return outcome
    }

    static func finish(_ supply: W.Handle, _ outcome: SupplyOutcome) {
        W.lock(supply)
        W.setState(supply, outcome == .ended ? .ended : .pinned)
        W.unlock(supply)
        W.signalFinished(supply)
    }

    static func awaitFinished(_ supply: W.Handle) -> SupplyOutcome {
        while true {
            let token = W.changeToken()
            W.lock(supply)
            let s = W.state(supply)
            W.unlock(supply)
            if s == .ended { return .ended }
            if s == .pinned { return .pinned }
            W.await(token, deadline: ~0)
        }
    }
}
