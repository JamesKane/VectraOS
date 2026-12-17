// [BM] The dispatcher of the calls that exist (include/athanor/abi.h): a call number and up to three argument registers in, a
// status and up to three result registers out. It touches the domain's capability table and the object arenas and nothing
// else, so the architecture's trap entry only moves registers; the host runs the same code. A number that is 0, retired
// or not yet made answers `unsupported`.

struct SyscallResult {
    var status: Status
    var r1: UInt64 = 0, r2: UInt64 = 0, r3: UInt64 = 0
}

enum Syscall {
    /// `table` is the calling domain's capability table; `arena` gives the arena of a kind.
    static func dispatch(table: UInt64, arena: (Kind) -> UInt64, number: UInt64, _ a0: UInt64, _ a1: UInt64, _ a2: UInt64) -> SyscallResult {
        guard number >> 32 == 0, let call = Call(rawValue: UInt32(truncatingIfNeeded: number)) else { return SyscallResult(status: .unsupported) }
        let h = Handle(raw: a0)
        switch call {
        case .capClose:
            return SyscallResult(status: CapTable.close(table, h))
        case .capAttenuate:
            guard a1 >> 32 == 0 else { return SyscallResult(status: .invalid) }
            return SyscallResult(status: CapTable.attenuate(table, h, keep: Rights(bits: UInt32(truncatingIfNeeded: a1))))
        case .capCopy:
            guard a1 >> 32 == 0 else { return SyscallResult(status: .invalid) }
            let (s, n) = CapTable.copy(table, h, rights: Rights(bits: UInt32(truncatingIfNeeded: a1)), arena: arena)
            return SyscallResult(status: s, r1: n?.raw ?? 0)
        case .capInfo:
            let (s, kind, rights) = CapTable.info(table, h)
            return SyscallResult(status: s, r1: UInt64(kind.rawValue), r2: UInt64(rights.bits))
        }
    }
}
