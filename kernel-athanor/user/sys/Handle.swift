// [BM] A capability this domain owns (abi.h: one 64-bit register: slot and generation). `~Copyable`: one owner holds it, and it closes when
// dropped. `release()` gives up ownership without closing; `raw` is for putting it in a message or a call.

public struct Rights {
    public var bits: UInt64
    public init(_ bits: UInt64) { self.bits = bits }
    public static let grant = Rights(1 << 0), destroy = Rights(1 << 1), inspect = Rights(1 << 2), manage = Rights(1 << 4)
    public static let mapRead = Rights(1 << 8), mapWrite = Rights(1 << 9), mapExec = Rights(1 << 10)
    public static let bind = Rights(1 << 8), start = Rights(1 << 8), call = Rights(1 << 8), reply = Rights(1 << 9)
    public static let raise = Rights(1 << 8), wait = Rights(1 << 9), kill = Rights(1 << 8)
    public static func | (a: Rights, b: Rights) -> Rights { Rights(a.bits | b.bits) }
}

@frozen public struct Handle: ~Copyable {
    public let raw: UInt64

    /// Takes ownership of a raw handle (one a message delivered, or a call made).
    public init(raw: UInt64) { self.raw = raw }

    public consuming func release() -> UInt64 { let r = raw; discard self; return r }

    deinit { _ = sys(Call.capClose, raw) }

    /// Another handle to the same object, with `rights` (a subset of this one's; it needs GRANT).
    public func copy(_ rights: Rights) throws(Status) -> Handle {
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

    /// This handle with fewer rights; it is gone either way.
    public consuming func attenuate(_ keep: Rights) throws(Status) -> Handle {
        let r = sys(Call.capAttenuate, raw, keep.bits)
        try r.check()
        return self
    }
}
