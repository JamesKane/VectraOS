// [BM] The end of a lease (design 05 section 4): who severs it, in what order, and when it may be said to be over. Generic over what it takes apart
// (`LeaseEndWorld`), so that the model checker runs the file the kernel compiles (kernel/tests/Model/LeaseModel.swift).
//
// A lease's state only grows: held, quiescing (its holders are told to stop), severing (one core is taking it apart), clear. A program is told less
// (`told`): until all of it is gone a lease that is severed is quiescing.
//   - The state goes up before anything is taken apart, and whoever makes something of the lease looks at the state: under the domain's lock for a
//     mapping or a port range, which the walk that takes them takes too, so none is there after it; after it has made anything else, to end it itself.
//   - One core severs a lease. Another that is asked to waits until it is clear.
//   - What was derived from it is severed too, at any depth. A lease's budget ends once it is apart, which makes its children orphans, and refuses new
//     ones: so an orphan is found by whoever looks, and is taken by one. An orphan another core has taken is waited for. (Nobody waits while a
//     lease it took still has its budget, so no two wait for each other.)
//   - The lease that was named is clear, and its holder told, after everything derived from it is gone.
// Lines, streams and traps end when the last call at work on them is done, which may be a moment later: they reach nothing by then that a program has.

enum LeaseOrphan { case none, taken, claimed(UInt64) }

protocol LeaseEndWorld {
    static func state(_ arena: (Kind) -> UInt64, _ lease: UInt64) -> UInt64
    /// The larger of the state and `v`, in one step; what it was.
    static func raise(_ arena: (Kind) -> UInt64, _ lease: UInt64, to v: UInt64) -> UInt64
    /// Ends the windows, lines, streams and traps made of the lease itself, and takes its mappings and port ranges out of every domain.
    static func takeApart(_ arena: (Kind) -> UInt64, _ lease: UInt64)
    static func endBudget(_ lease: UInt64)
    /// A lease whose budget is live and whose parent's isn't: raised to severing and pinned, if it was not another core's.
    static func orphan(_ arena: (Kind) -> UInt64) -> LeaseOrphan
    static func unpin(_ arena: (Kind) -> UInt64, _ lease: UInt64)
    /// The holder is told: 1 quiescing, 2 clear.
    static func tell(_ lease: UInt64, _ told: UInt64)
    static func pause()
}

enum LeaseState {
    static let held: UInt64 = 0, quiescing: UInt64 = 1, severing: UInt64 = 2, clear: UInt64 = 3
    static func told(_ s: UInt64) -> UInt64 { s < severing ? s : s - 1 }
}

enum LeaseEnd<W: LeaseEndWorld> {
    /// `false`: it was past held already.
    static func quiesce(_ arena: (Kind) -> UInt64, _ lease: UInt64) -> Bool {
        guard W.raise(arena, lease, to: LeaseState.quiescing) == LeaseState.held else { return false }
        W.tell(lease, 1)
        return true
    }

    /// Returns once the lease, which the caller pins, is clear.
    static func sever(_ arena: (Kind) -> UInt64, _ lease: UInt64) {
        guard W.raise(arena, lease, to: LeaseState.severing) < LeaseState.severing else {
            while W.state(arena, lease) != LeaseState.clear { W.pause() }
            return
        }
        W.takeApart(arena, lease)
        W.endBudget(lease)
        while true {                                                            // one at a time, from a scan of a bounded table, so the depth costs no stack
            let next = W.orphan(arena)
            if case .none = next { break }
            guard case .claimed(let o) = next else { W.pause(); continue }
            W.takeApart(arena, o)
            W.endBudget(o)
            over(arena, o)
            W.unpin(arena, o)
        }
        over(arena, lease)
    }

    private static func over(_ arena: (Kind) -> UInt64, _ lease: UInt64) {
        _ = W.raise(arena, lease, to: LeaseState.clear)
        W.tell(lease, 2)
    }
}
