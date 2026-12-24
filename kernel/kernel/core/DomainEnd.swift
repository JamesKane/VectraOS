// [BM] When a domain is over, and who reaps it: the count of its threads against its state (`Domain.state`: 0 live, 1 dying, 2 claimed by a reap, 3
// dead). Generic over where the two words live (`DomainEndWorld`), so that the model checker runs the file the kernel compiles
// (kernel/tests/Model/ReapModel.swift). Every access is sequentially consistent.
//
// A thread is counted in before anyone can find it, and out as the last thing of its end. A killer counts itself in as a thread while it marks and
// ends the others, so the domain isn't reaped under it, nor before a second killer's mark, which would undo the reap's. Whoever takes a dying
// domain's count to zero reaps it, unless the count has gone up again: the last thread of a live domain may count itself out and only then find the
// state dying, by a killer that has counted itself in since and is still at it, and that killer reaps. Of several that would, the claim lets one. A thread made while the domain is killed is seen by the kill's scan,
// or its maker sees the state: each stores its side, then reads the other's.

protocol DomainEndWorld {
    /// Adds `delta` (1 or minus one) to the count of threads; what it was.
    static func count(_ domain: UInt64, _ delta: UInt64) -> UInt64
    static func threads(_ domain: UInt64) -> UInt64
    static func state(_ domain: UInt64) -> UInt64
    static func exchangeState(_ domain: UInt64, _ v: UInt64) -> UInt64
    /// The larger of the state and `v`, in one step; what it was.
    static func raiseState(_ domain: UInt64, _ v: UInt64) -> UInt64
}

enum DomainEnd<W: DomainEndWorld> {
    static func threadAdded(_ domain: UInt64) { _ = W.count(domain, 1) }

    /// `true`: it was the last and the domain is dying, so the caller reaps it.
    static func threadEnded(_ domain: UInt64) -> Bool { W.count(domain, UInt64.max) == 1 && W.state(domain) == 1 && W.threads(domain) == 0 }

    /// A kill: `first` runs for one killer alone (the exit code, and an end to each thread). It is told whether there may be threads: counted after
    /// the state says dying, so one that is not counted yet has a maker that will see the state; another killer counts as one.
    /// `true`: no thread is left, and the caller reaps.
    static func mark(_ domain: UInt64, first: (_ threads: Bool) -> Void) -> Bool {
        threadAdded(domain)
        if W.state(domain) == 0, W.exchangeState(domain, 1) == 0 { first(W.threads(domain) > 1) }
        return threadEnded(domain)
    }

    /// One reap a domain. The maximum: a claim that comes late leaves a dead domain dead.
    static func claim(_ domain: UInt64) -> Bool { W.raiseState(domain, 2) < 2 }
}
