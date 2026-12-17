// [BM] The kernel's status values (abi.h ath_status), as the error a Sys call throws. 0 is Ok and is never thrown.

public enum Status: UInt32, Error, Equatable {
    case ok = 0x00, badHandle = 0x01, noRights = 0x02, invalid = 0x03, wouldBlock = 0x04, noMemory = 0x05, unsupported = 0x06
    case budgetExceeded = 0x07, busy = 0x0a, revoked = 0x0e, timedOut = 0x15, canceled = 0x17, stale = 0x18, poisoned = 0x19, limit = 0x1a
    /// A status the header does not name (a newer kernel): kept as itself.
    case other = 0xffff_ffff

    @inline(__always) init(raw: UInt64) { self = Status(rawValue: UInt32(truncatingIfNeeded: raw)) ?? .other }
}

extension Reply {
    /// Throws the call's status unless it is Ok.
    @inline(__always) public func check() throws(Status) {
        if status != 0 { throw Status(raw: status) }
    }
}
