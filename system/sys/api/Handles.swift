// SPDX-License-Identifier: BSD-3-Clause

// Sys: what programs use to reach the kernel, Athanor's ABI as typed calls
// (abi.h; the calls in backend/native). Every call throws `Status`; a handle
// a call returns is owned (`Handle`).

@_exported import SysABI

/// A capability this domain owns (abi.h: one 64-bit register, slot and
/// generation). It is `~Copyable`, so exactly one owner holds it, and it
/// closes when dropped. `release()` gives up ownership without closing;
/// `raw` is for putting it in a message or a call.
@frozen public struct Handle: ~Copyable {
    public let raw: UInt64

    /// Takes ownership of a raw handle (one a message delivered, or a call made).
    public init(raw: UInt64) { self.raw = raw }

    /// Gives up ownership: the handle stays open, and the caller is now
    /// responsible for it (usually by writing it into a message).
    public consuming func release() -> UInt64 { let r = raw; discard self; return r }

    deinit { _ = sys(Call.capClose, raw) }

    /// Whether `raw` names an open handle of this program.
    public static func isOpen(raw: UInt64) -> Bool { sys(Call.capInfo, raw).status != Status.badHandle.rawValue }

    /// Another handle to the same object, with `rights` (a subset of this one's; it needs GRANT).
    public func duplicate(_ rights: Rights) throws(Status) -> Handle {
        let r = sys(Call.capCopy, raw, rights.bits)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// A copy placed in `domain`'s table (it needs MANAGE): the new handle's number there, which is not ours to own.
    public func grant(to domain: borrowing Handle, _ rights: Rights) throws(Status) -> UInt64 {
        let r = sys(Call.capCopy, raw, rights.bits, domain.raw)
        try r.check()
        return r.r1
    }

    /// This handle with fewer rights (`keep`); this one is gone either way.
    public consuming func replace(_ keep: Rights) throws(Status) -> Handle {
        let r = sys(Call.capAttenuate, raw, keep.bits)
        try r.check()
        return self
    }
}

public enum Clock {
    /// The counter's rate (the support page; no call).
    public static var hz: UInt64 { load64(supportPage + 16) }
    /// The counter's present value.
    public static func now() -> UInt64 { ath_counter() }

    /// Nanoseconds on the counter: the monotonic clock, the time base of every deadline.
    public static func monotonic() -> Int64 {
        let hz = Clock.hz, t = Clock.now()
        guard hz != 0 else { return 0 }
        return Int64(truncatingIfNeeded: (t / hz) &* 1_000_000_000 &+ (t % hz) &* 1_000_000_000 / hz)
    }

    /// Nanoseconds since 1970-01-01 UTC: the firmware's clock as the loader read it (the support page), and the counter's time since. Without a
    /// clock it counts from boot like `monotonic`.
    public static func realtime() -> Int64 {
        let seconds = load64(supportPage + 32), at = load64(supportPage + 40), hz = Clock.hz, t = Clock.now()
        guard seconds != 0, hz != 0, t >= at else { return monotonic() }
        let since = t - at
        return Int64(truncatingIfNeeded: seconds &* 1_000_000_000 &+ (since / hz) &* 1_000_000_000 &+ (since % hz) &* 1_000_000_000 / hz)
    }

    /// Whether the machine's clock was read at boot.
    public static var hasRealtime: Bool { load64(supportPage + 32) != 0 }
}

/// Sleeps until the monotonic time `deadline` (ns).
public func sleep(until deadline: Int64) {
    var word: UInt32 = 0
    while Clock.monotonic() < deadline {
        _ = sys(Call.addrWait, address(of: &word), 0, UInt64(max(deadline, 2)), 0)
    }
}
