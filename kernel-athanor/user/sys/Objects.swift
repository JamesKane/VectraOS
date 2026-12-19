// [BM] The kernel's objects as typed calls: Memory, Endpoint (with badges and reply tokens), Signal, WaitSet, Domain and the program's
// own startup facts. Every call throws `Status`; a handle it returns is owned (`Handle`).

// MARK: this program

public enum Process {
    nonisolated(unsafe) static var ownRaw: UInt64 = 0
    nonisolated(unsafe) static var schedRaw: UInt64 = 0
    nonisolated(unsafe) static var epochValue: UInt64 = 0
    /// Which start of its service this is (the launcher counts them, from 1; 0 when no launcher started it).
    public static var epoch: UInt64 { epochValue }
    /// The Domain handle of this program (its parent made it and sent it at startup), borrowed: do not close.
    public static var own: UInt64 { ownRaw }
    public static var sched: UInt64 { schedRaw }
    public static func use(own: UInt64, sched: UInt64) { ownRaw = own; schedRaw = sched; floorInit(domain: own, sched: sched) }

    /// Ends this program's domain with `code`.
    public static func exit(_ code: UInt64) -> Never {
        _ = sys(Call.domainKill, ownRaw, code)
        while true {}
    }
}

public enum Clock {
    /// The counter's rate and its present value (the support page; no call).
    public static var hz: UInt64 { load64(supportPage + 16) }
    public static func now() -> UInt64 { ath_counter() }
}

public enum Log {
    public static func write(_ text: StaticString) { log(text) }
    /// Writes a line of text (a String's bytes).
    public static func write(_ text: String) {
        var t = text
        t.withUTF8 { b in _ = sys(Call.logWrite, UInt64(UInt(bitPattern: b.baseAddress)), UInt64(b.count)) }
    }
}

// MARK: Memory

public enum Memory {
    /// A Memory of `pages` pages; `eager` makes every page now. The handle may be mapped, granted and sent.
    public static func create(pages: UInt64, eager: Bool = false) throws(Status) -> Handle {
        let r = sys(Call.memCreate, pages, eager ? 1 : 0)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// Maps `length` bytes of `memory` from `offset` into this domain, anywhere; the address.
    public static func map(_ memory: borrowing Handle, offset: UInt64 = 0, length: UInt64, _ prot: UInt64) throws(Status) -> UInt64 {
        let r = sys(Call.vmMap, Process.own, memory.raw, offset, length, 0, prot)
        try r.check()
        return r.r1
    }

    public static func unmap(_ address: UInt64, length: UInt64) throws(Status) {
        try sys(Call.vmUnmap, Process.own, address, length).check()
    }
}

extension Memory {
    /// A Memory's size in pages now, and whether it is resizable or paged (cap_info).
    public static func info(_ memory: borrowing Handle) throws(Status) -> (pages: UInt64, resizable: Bool, paged: Bool) {
        let r = sys(Call.capInfo, memory.raw)
        try r.check()
        guard r.r1 == 4 else { throw .invalid }
        return (r.r3 & 0x0fff_ffff_ffff_ffff, r.r3 >> 60 & 1 != 0, r.r3 >> 60 & 2 != 0)
    }
}

// MARK: Endpoint

/// The right to answer one call: consumed by `Endpoint.reply`. Dropped, it closes (the caller is told Canceled when its holder ends).
@frozen public struct ReplyToken: ~Copyable {
    let raw: UInt64
    init(raw: UInt64) { self.raw = raw }
    deinit { _ = sys(Call.capClose, raw) }
}

/// What `receive` returns beside the message.
@frozen public struct Received: ~Copyable {
    public var token: ReplyToken
    public var tag: UInt64
    public var badge: UInt64
    /// A message from the kernel (a fault, or BADGE_GONE: tag 1, no token to answer).
    public var fromKernel: Bool
}

public enum Endpoint {
    public static func create() throws(Status) -> Handle {
        let r = sys(Call.endpointCreate)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// A handle that calls `endpoint` with `value` as its caller's identity (it needs MANAGE; the handle has CALL and GRANT).
    public static func badge(_ endpoint: borrowing Handle, value: UInt64) throws(Status) -> Handle {
        let r = sys(Call.badgeMint, endpoint.raw, value)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// Calls `target` (an Endpoint or a Badge) with `m`; the reply is in `m`, and its tag the result.
    public static func call(_ target: borrowing Handle, tag: UInt64, _ m: inout Message) throws(Status) -> UInt64 {
        let r = sys(Call.ipcCall, target.raw, m.address(), m.wordsArgument, tag, UInt64(Message.capacity))
        try r.check()
        m.take(words: r.r2)
        return r.r1
    }

    /// Waits for the next call (or kernel message) on `endpoint` (it needs REPLY); the message is in `m`. `deadline` 1 polls: `wouldBlock` when none is queued.
    public static func receive(_ endpoint: borrowing Handle, into m: inout Message, deadline: UInt64 = 0) throws(Status) -> Received {
        let r = sys(Call.ipcRecv, endpoint.raw, m.address(), UInt64(Message.capacity), deadline)
        try r.check()
        m.take(words: r.r3 & ~(1 << 63))
        return Received(token: ReplyToken(raw: r.r1), tag: r.r2, badge: r.r4, fromKernel: r.r3 >> 63 != 0)
    }

    /// Answers the call `token` names with `m` and `tag`.
    public static func reply(_ token: consuming ReplyToken, tag: UInt64, _ m: inout Message) throws(Status) {
        let r = sys(Call.ipcReply, token.raw, m.address(), m.wordsArgument, tag)
        try r.check()
    }
}

// MARK: Signal and WaitSet

public enum Signal {
    public static func create() throws(Status) -> Handle {
        let r = sys(Call.signalCreate)
        try r.check()
        return Handle(raw: r.r1)
    }
    public static func raise(_ signal: borrowing Handle, _ bits: UInt64) throws(Status) { try sys(Call.signalRaise, signal.raw, bits).check() }
    /// Waits until a bit of `mask` is set (absolute `deadline` in ns, 0 for none) and takes the bits.
    public static func wait(_ signal: borrowing Handle, mask: UInt64, deadline: UInt64 = 0) throws(Status) -> UInt64 {
        let r = sys(Call.signalWait, signal.raw, mask, deadline)
        try r.check()
        return r.r1
    }
}

/// Up to eight events from a `WaitSet.wait`: each is a cookie, the bits, and the source's kind (and 1 << 32 if it died).
public struct Events {
    var storage: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                  UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
    public var count = 0
    public init() { storage = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0) }
    mutating func address() -> UInt64 { withUnsafeMutablePointer(to: &storage) { UInt64(UInt(bitPattern: $0)) } }
    func word(_ i: Int) -> UInt64 { withUnsafePointer(to: storage) { p in p.withMemoryRebound(to: UInt64.self, capacity: 32) { unsafe $0[i] } } }
    public func cookie(_ i: Int) -> UInt64 { word(i * 4) }
    public func bits(_ i: Int) -> UInt64 { word(i * 4 + 1) }
    public func died(_ i: Int) -> Bool { word(i * 4 + 2) >> 32 & 1 != 0 }
}

public enum WaitSet {
    public static func create() throws(Status) -> Handle {
        let r = sys(Call.waitsetCreate)
        try r.check()
        return Handle(raw: r.r1)
    }
    /// Watches `source` (a Signal, an Endpoint or a Domain) for `mask`; mask 0 stops.
    public static func watch(_ set: borrowing Handle, _ source: borrowing Handle, mask: UInt64, cookie: UInt64) throws(Status) {
        try sys(Call.waitsetWatch, set.raw, source.raw, mask, cookie).check()
    }
    /// Waits for events (absolute `deadline` ns; 0 for none).
    public static func wait(_ set: borrowing Handle, into events: inout Events, deadline: UInt64 = 0) throws(Status) {
        let r = sys(Call.waitsetWait, set.raw, events.address(), 8, deadline)
        try r.check()
        events.count = Int(r.r1)
    }
}

// MARK: Domain

public enum Domain {
    /// An empty domain; `authority` bits (1 LOG, 2 MINT_EXEC) only as far as the caller holds them.
    public static func create(authority: UInt64 = 0) throws(Status) -> Handle {
        let r = sys(Call.domainCreate, authority)
        try r.check()
        return Handle(raw: r.r1)
    }
    public static func kill(_ domain: borrowing Handle, code: UInt64) throws(Status) { try sys(Call.domainKill, domain.raw, code).check() }
    /// State (0 live, 1 dying, 2 ended), exit code, live threads.
    public static func info(_ domain: borrowing Handle) throws(Status) -> (state: UInt64, code: UInt64, threads: UInt64) {
        let r = sys(Call.domainInfo, domain.raw)
        try r.check()
        return (r.r1, r.r2, r.r3)
    }
    /// Makes the domain's unfillable faults calls on `endpoint` (an Endpoint or Badge with CALL).
    public static func bindFaults(_ domain: borrowing Handle, to endpoint: borrowing Handle) throws(Status) {
        try sys(Call.faultBind, domain.raw, endpoint.raw).check()
    }
}
