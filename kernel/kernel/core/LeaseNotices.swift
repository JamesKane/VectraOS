// [BM] A lease's end, told (design 05 §4): a holder names a Signal and two sets of bits, and the kernel raises the first when the lease starts
// ending (Held -> Quiescing: END) and the second once it is severed (Clear: DONE, a second END, END with GONE, its parent severed, its maker's
// domain ending). The Signal is the holder's own, so a Wait_Set watches it with everything else the holder waits for; nothing polls STATE.
//     lease op 19 NOTIFY(lease, signal, quiescing bits, clear bits): the lease needs INSPECT, the signal RAISE; signal 0 unbinds. Bits are
//       32 each (`invalid` past). A lease already quiescing raises the first set at once, one already clear the second. One binding a lease:
//       a second replaces the first. The binding is weak: a Signal that has ended is skipped.
// The table (one frame): word 0 the lock, then two words for each lease slot from word 2: (signal index + 1) | signal generation << 16, and
// quiescing bits | clear bits << 32. A binding is read under the lock and raised after it drops (a raise takes the signal's lock and a Wait_Set's).
// A binder writes, then reads the lease's state; an ender writes the state, then reads the binding: each sees the other's write through the lock,
// so a notice can come twice (the bits are sticky) but is never missed.

enum LeaseNotices {
    static let opNotify: UInt64 = 19
    /// Lease slots the frame holds: at least the lease arena's, the same on every machine (ArenaSizes.swift). A signal's index + 1 has 16 bits here, which
    /// caps the signal arena.
    static let slots: UInt64 = 511
    nonisolated(unsafe) private static var stored: UInt64 = 0
    private static var table: UInt64 { unsafe stored }
    private static func lock() { unsafe CoreWorld.lock(Crucible.pointer(table)) }
    private static func unlock() { unsafe CoreWorld.unlock(Crucible.pointer(table)) }
    private static func at(_ lease: UInt64) -> UInt64 { table + (2 + lease * 2) * 8 }

    static func boot() -> Bool {
        guard let f = FrameTable.alloc() else { return false }
        unsafe stored = f
        return true
    }
    static func shutdown() { if table != 0 { FrameTable.free(table); unsafe stored = 0 } }

    /// A lease slot made anew (ROOT, DERIVE): no binding from the slot's last lease.
    static func reset(lease: UInt64) {
        guard table != 0, lease < slots else { return }
        lock(); Crucible.writeWord(at(lease), 0); Crucible.writeWord(at(lease) + 8, 0); unlock()
    }

    /// The lease has moved to `state` (1 quiescing, 2 clear): its holder's bits are raised. Clear ends the binding.
    static func moved(lease: UInt64, to state: UInt64) {
        guard table != 0, lease < slots else { return }
        lock()
        let w0 = Crucible.readWord(at(lease)), w1 = Crucible.readWord(at(lease) + 8)
        if state == 2 { Crucible.writeWord(at(lease), 0); Crucible.writeWord(at(lease) + 8, 0) }
        unlock()
        raise(w0, state == 1 ? w1 & 0xffff_ffff : w1 >> 32)
    }

    private static func raise(_ w0: UInt64, _ bits: UInt64) {
        guard w0 & 0xffff != 0, bits != 0 else { return }
        let base = Kernel.arena(.signal), index = (w0 & 0xffff) - 1
        guard case .pinned = Arena.pin(base, index, generation: w0 >> 16) else { return }          // the signal has ended: nobody to tell
        Signals.raise(Arena.data(base, index), bits)
        Arena.unpin(base, index)
    }

    /// lease op 19 NOTIFY(lease, signal, quiescing bits, clear bits).
    static func notify(_ table: UInt64, _ arena: (Kind) -> UInt64, _ a1: UInt64, signal a2: UInt64, quiescing a3: UInt64, clear a4: UInt64) -> SyscallResult {
        guard a3 >> 32 == 0, a4 >> 32 == 0 else { return SyscallResult(status: .invalid) }
        let (s, e) = CapTable.resolve(table, Handle(raw: a1), kind: .lease, need: .inspect, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.lease), e.index) }
        guard Self.table != 0, e.index < slots else { return SyscallResult(status: .noMemory) }
        var w0: UInt64 = 0
        if a2 != 0 {
            let (ss, se) = CapTable.resolve(table, Handle(raw: a2), kind: .signal, need: .raise, arena: arena)
            guard ss == .ok, let se else { return SyscallResult(status: ss) }
            Arena.unpin(arena(.signal), se.index)
            guard se.objectGeneration < 1 << 48 else { return SyscallResult(status: .limit) }
            w0 = (se.index + 1) | se.objectGeneration << 16
        }
        lock()
        Crucible.writeWord(at(e.index), w0); Crucible.writeWord(at(e.index) + 8, a3 | a4 << 32)
        unlock()
        let state = Arena.tag(arena(.lease), e.index)                    // read after the binding is written: an end meanwhile is seen here or there
        if state == LeaseState.clear { raise(w0, a4) } else if state != LeaseState.held { raise(w0, a3) }
        return SyscallResult(status: .ok)
    }
}
