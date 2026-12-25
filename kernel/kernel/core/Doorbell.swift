// [BM] Doorbell (design 02 section 5): a capability to raise a fixed set of bits on one Signal, and the notice that its last holder is gone.
// The maker of a Signal (MANAGE on it) makes a doorbell for each peer with the bits that peer may ring and the bits that say the peer has gone;
// the peer rings with `RING` and can raise nothing else. A doorbell dies at its last handle (it counts every handle, CapTable.counts), whether
// closed or left by a domain that ended, and its death raises its gone bits on the Signal: a side asleep on a ring wakes, and the bits it takes
// say its peer has gone. The maker gives its doorbell away (an IPC message copies the handle) and closes its own, or the notice waits for it too.
//
// Record (one frame): word 0 the Signal's arena index, 1 its generation, 2 the ring bits, 3 the gone bits. The Signal is named by generation,
// not held: a Signal destroyed first makes a ring `Revoked` and the notice nothing. Part 2 (`close`) runs once, from the arena's destroy or the
// last unpin; it pins the Signal for the raise and takes no lock of its own, so it may run wherever the arena's part 2 may.

enum Doorbells {
    static let ringRight = Rights(bits: 1 << 8)
    private static let wSignal: UInt64 = 0, wGeneration: UInt64 = 1, wRing: UInt64 = 2, wGone: UInt64 = 3

    static func ringBits(_ d: UInt64) -> UInt64 { Crucible.readWord(d + wRing * 8) }
    static func goneBits(_ d: UInt64) -> UInt64 { Crucible.readWord(d + wGone * 8) }

    /// Raises `bits` on the Signal the record names, if it is still alive. `false`: it is gone.
    private static func raise(_ d: UInt64, _ bits: UInt64, handOver hands: Hands = .no) -> Bool {
        let base = Kernel.arena(.signal), index = Crucible.readWord(d + wSignal * 8)
        guard case .pinned = Arena.pin(base, index, generation: Crucible.readWord(d + wGeneration * 8)) else { return false }
        Signals.raise(Arena.data(base, index), bits, handOver: hands)
        Arena.unpin(base, index)
        return true
    }

    /// doorbell op CREATE(signal, ring bits, gone bits): needs MANAGE on the signal; ring bits nonzero, the two sets apart.
    static func create(_ table: UInt64, _ arena: (Kind) -> UInt64, signal: Handle, ring: UInt64, gone: UInt64) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, signal, kind: .signal, need: .manage, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.signal), e.index) }
        guard ring != 0, ring & gone == 0 else { return SyscallResult(status: .invalid) }
        guard let d = FrameTable.alloc() else { return SyscallResult(status: .noMemory) }
        Crucible.writeWord(d + wSignal * 8, e.index); Crucible.writeWord(d + wGeneration * 8, e.objectGeneration)
        Crucible.writeWord(d + wRing * 8, ring); Crucible.writeWord(d + wGone * 8, gone)
        guard let made = Arena.allocate(arena(.doorbell), data: d, owner: CapTable.owner(table)) else { FrameTable.free(d); return SyscallResult(status: .noMemory) }
        let rights = Rights(bits: Rights.grant.bits | Rights.inspect.bits | ringRight.bits)
        guard let h = CapTable.install(table, kind: .doorbell, index: made.index, objectGeneration: made.generation, rights: rights) else {
            Crucible.writeWord(d + wGone * 8, 0)                                         // never handed out: its end is no notice
            Arena.destroy(arena(.doorbell), made.index, generation: made.generation)
            return SyscallResult(status: .noMemory)
        }
        return SyscallResult(status: .ok, r1: h.raw)
    }

    /// doorbell op RING(doorbell): raises its ring bits; `Revoked` when its Signal is gone.
    static func ring(_ table: UInt64, _ arena: (Kind) -> UInt64, _ h: Handle) -> SyscallResult {
        let (s, e) = CapTable.resolve(table, h, kind: .doorbell, need: ringRight, arena: arena)
        guard s == .ok, let e else { return SyscallResult(status: s) }
        defer { Arena.unpin(arena(.doorbell), e.index) }
        let d = Arena.data(arena(.doorbell), e.index)
        return SyscallResult(status: raise(d, ringBits(d), handOver: .notice) ? .ok : .revoked)
    }

    /// Part 2 of the doorbell's destroy: its gone bits are raised (its last holder has gone), and the record is freed.
    static func close(_ d: UInt64) {
        let gone = goneBits(d)
        if gone != 0 { _ = raise(d, gone) }
        FrameTable.free(d)
    }
}
