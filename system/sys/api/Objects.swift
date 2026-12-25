// SPDX-License-Identifier: BSD-3-Clause

// The kernel's objects as typed calls: this program (Process, Thread),
// Memory, Endpoint (with badges and reply tokens) and its Message, Signal,
// WaitSet, Domain, and Counter, a Memory word and a Signal. Every call
// throws `Status`; a handle it returns is owned (`Handle`).

import Synchronization

// MARK: this program

public enum Process {
    /// Which start of its service this is (the launcher counts them, from 1; 0 when no launcher started it).
    public static var epoch: UInt64 { ownEpoch }
    /// The Domain handle of this program (its parent made it and sent it at startup), borrowed: do not close.
    public static var own: UInt64 { ownDomain }
    /// The scheduling context its threads run under, borrowed.
    public static var sched: UInt64 { ownSched }

    nonisolated(unsafe) static var movedTo: String? = nil
    nonisolated(unsafe) static var movedLock: UInt32 = 0
    /// The program's current directory, an absolute path: the one it was started in until it is set (chdir). A program started from now on
    /// gets it, unless its `StartupBuilder` says otherwise.
    public static var directory: String {
        get {
            let word = address(of: &movedLock)
            lock(word)
            let moved = movedTo
            unlock(word)
            if let moved { return moved }
            return Startup.current.directory
        }
        set {
            let word = address(of: &movedLock)
            lock(word)
            defer { unlock(word) }
            movedTo = newValue
        }
    }

    /// Ends this program's domain with `code`; on the floor, once its exit handlers have run and stdout is written out.
    public static func exit(code: UInt64) -> Never { endProgram(code) }

    /// Says why this program can't go on, after its name, and ends it: to
    /// who started it with a standard error or output, which hears `why` as
    /// its status too, else to the log.
    public static func fail(_ why: String) -> Never {
        // Bytes, not Characters: tier 0 has no grapheme tables.
        var name: [UInt8] = []
        for b in (Startup.current.args.first ?? "").utf8 { if b == 0x2f { name = [] } else { name.append(b) } }
        name += [0x3a, 0x20]
        let text = Array(why.utf8)
        // One whose text says its name already isn't named twice.
        let line = name.count == 2 || text.starts(with: name) ? text : name + text
        failProgram(why, String(decoding: line, as: UTF8.self) + "\n")
    }
}

final class ThreadBody: @unchecked Sendable {
    let run: @Sendable () -> Void
    init(_ run: @escaping @Sendable () -> Void) { self.run = run }
}

nonisolated(unsafe) let threadBodyEntry: @convention(c) (UInt64) -> Void = { raw in
    let box = Unmanaged<ThreadBody>.fromOpaque(UnsafeRawPointer(bitPattern: UInt(raw))!).takeRetainedValue()
    box.run()
}

public enum Thread {
    /// Starts `body` on a thread of this domain (a stack of 16 pages, 64 on the floor); the thread's handle, which the caller may `release()`.
    public static func spawn(_ body: @escaping @Sendable () -> Void) throws(Status) -> Handle {
        let box = Unmanaged.passRetained(ThreadBody(body))
        let raw = UInt64(UInt(bitPattern: box.toOpaque()))
        let t = startThread(threadBodyEntry, raw, pages: 16)
        if t == 0 { box.release(); throw Status.noMemory }
        return Handle(raw: t)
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

    /// A Memory of `pages` physically contiguous pages, zeroed, for the device behind `stream` (its handle needs MANAGE): the first page's address is
    /// a multiple of 2^`alignLog2` bytes (0: a page). It comes from the pool the kernel set aside at boot, `noMemory` when that has no such run.
    /// `Stream.attach` then gives the pages' device addresses.
    /// `uncached`: as `uncached(pages:stream:)` too.
    public static func contiguous(pages: UInt64, alignLog2: UInt64 = 0, uncached: Bool = false, stream: borrowing Handle) throws(Status) -> Handle {
        let r = sys(Call.memCreate, pages, uncached ? 1 << 4 | 1 << 5 : 1 << 4, 0, 0, stream.raw, alignLog2)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// A Memory of `pages` pages, zeroed and there now, that no mapping caches, in any program: what the device behind `stream` (its handle needs
    /// MANAGE) writes is read as it is, and what is written the device reads, though it does not see the CPUs' caches. No system call takes a buffer
    /// in it. On amd64, where devices see the caches, its mappings are cached as any other's.
    public static func uncached(pages: UInt64, stream: borrowing Handle) throws(Status) -> Handle {
        let r = sys(Call.memCreate, pages, 1 << 5, 0, 0, stream.raw, 0)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// A Memory of `length` bytes copied from `bytes`, to read, map, run and give on, that nothing can write: it is filled through a mapping that
    /// ends here, and the one handle that could map it so is closed. Only a program with MINT_EXEC can make one (`noRights`).
    public static func runnable(copying bytes: UnsafeRawPointer, length: UInt64) throws(Status) -> Handle {
        let pages = (length + 4095) >> 12
        let r = sys(Call.memCreate, pages, 3)                                      // eager, and executable
        try r.check()
        let made = Handle(raw: r.r1)
        let view = try map(made, length: pages << 12, Prot.read | Prot.write)
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(view))!.copyMemory(from: bytes, byteCount: Int(length))
        try unmap(view, length: pages << 12)
        return try made.duplicate(Rights.mapRead | Rights.mapExec | Rights.inspect | Rights.grant)
    }

    /// Maps `length` bytes of `memory` from `offset` into this domain, anywhere; the address.
    public static func map(_ memory: borrowing Handle, offset: UInt64 = 0, length: UInt64, _ prot: UInt64) throws(Status) -> UInt64 {
        let r = sys(Call.vmMap, Process.own, memory.raw, offset, length, 0, prot)
        try r.check()
        mapped.wrappingAdd(1, ordering: .relaxed)
        return r.r1
    }

    /// Takes away the mapping `map` made.
    public static func unmap(_ address: UInt64, length: UInt64) throws(Status) {
        try sys(Call.vmUnmap, Process.own, address, length).check()
        mapped.wrappingSubtract(1, ordering: .relaxed)
    }

    static let mapped = Atomic<Int>(0)
    /// How many mappings this program has made and not ended, of Memories and Windows. The domain has more: the program's segments, its
    /// stacks and its heap.
    public static var mappings: Int { mapped.load(ordering: .relaxed) }
}

extension Memory {
    /// A Memory's size in pages now, and whether it is resizable or paged (cap_info).
    public static func info(_ memory: borrowing Handle) throws(Status) -> (pages: UInt64, resizable: Bool, paged: Bool) {
        let r = sys(Call.capInfo, memory.raw)
        try r.check()
        guard r.r1 == 4 else { throw .invalid }
        return (r.r3 & 0x0fff_ffff_ffff_ffff, r.r3 >> 60 & 1 != 0, r.r3 >> 60 & 2 != 0)
    }

    /// Whether no mapping of a Memory caches it (`uncached`, and `contiguous` with it).
    public static func isUncached(_ memory: borrowing Handle) throws(Status) -> Bool {
        let r = sys(Call.capInfo, memory.raw)
        try r.check()
        guard r.r1 == 4 else { throw .invalid }
        return r.r3 >> 60 & 8 != 0
    }

    /// A Memory of `pages` pages that `resize` can take up to `max`, whose pages `pager` (an Endpoint or a Badge of one, with CALL) is asked for: a
    /// touch of one that isn't there is a call from the kernel on it, tag 2, of the thread, the page, 1 and whether it is a write, and the thread goes
    /// on at a reply of tag 0, which the pager gives once it has supplied the page (`supply`). The badge names the Memory.
    public static func paged(pages: UInt64, max: UInt64, pager: borrowing Handle) throws(Status) -> Handle {
        let r = sys(Call.memCreate, pages, 4 | 8, max, pager.raw)
        try r.check()
        return Handle(raw: r.r1)
    }

    /// Changes a resizable Memory's size. What is mapped past a smaller one's end faults, and a page that comes back is a hole.
    public static func resize(_ memory: borrowing Handle, pages: UInt64) throws(Status) { try sys(Call.mem, 0, memory.raw, pages).check() }

    /// Fills `count` pages (at most 512) of a paged Memory from page `first` with copies of `source`'s from its first, those that aren't there
    /// yet; one that is stays as it is, and a hole of `source` is a page of zeroes.
    public static func supply(_ memory: borrowing Handle, first: UInt64, from source: borrowing Handle, count: UInt64) throws(Status) {
        try sys(Call.mem, 1, memory.raw, first, source.raw, 0, count).check()
    }

    /// Maps the first `length` bytes (whole pages) of a Memory another program gave: `invalid` for one that program could take the pages of
    /// away again (resizable) or never supply (paged), or that is shorter, any of which would fault whoever reads the mapping.
    public static func map(shared memory: borrowing Handle, length: UInt64, _ prot: UInt64) throws(Status) -> UInt64 {
        let i = try info(memory)
        guard !i.resizable, !i.paged, length <= i.pages * 4096 else { throw .invalid }
        return try map(memory, length: length, prot)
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
    /// `deadline` (0 none) bounds the wait for a server to take the call: `timedOut` if none has by then.
    public static func call(_ target: borrowing Handle, tag: UInt64, _ m: inout Message, deadline: UInt64 = 0) throws(Status) -> UInt64 {
        let r = sys(Call.ipcCall, target.raw, m.address(), m.wordsArgument, tag, UInt64(Message.capacity), deadline)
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

// MARK: Channel

/// A connection between two ends: an Endpoint, which serves, and a badge on it, which calls. A pair is one connection's; a program that
/// makes many gives its dispatcher's own endpoint more badges instead (`IPCDispatcher.connect`).
public enum Channel {
    /// The badge value of a pair's calling end.
    public static var clientBadge: UInt64 { ~0 }

    /// `a` calls (give it away) and `b` serves. What serves `b` hears BADGE_GONE when `a`'s last copy closes.
    public static func create() throws(Status) -> Ends {
        let endpoint = try Endpoint.create()
        let badge = try Endpoint.badge(endpoint, value: clientBadge)
        return Ends(a: badge, b: endpoint)
    }

    @frozen public struct Ends: ~Copyable {
        public let a: Handle
        public let b: Handle
        public init(a: consuming Handle, b: consuming Handle) { self.a = a; self.b = b }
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

// MARK: randomness

/// 32 bytes from the kernel's generator (a ChaCha20 stream it keyed at boot from the CPU, the firmware and the counter): for keys and seeds.
public func random() throws(Status) -> [UInt8] {
    let r = sys(Call.random)
    try r.check()
    var out = [UInt8](repeating: 0, count: 32)
    let words = [r.r1, r.r2, r.r3, r.r4]
    var i = 0
    while i < 32 { out[i] = UInt8(truncatingIfNeeded: words[i / 8] >> UInt64((i % 8) * 8)); i += 1 }
    return out
}

/// The kernel's random bytes, as many as are asked for: keys, nonces, GUIDs.
public enum CPRNG {
    public static func draw(count: Int) throws(Status) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        while out.count < count {
            let more = try random()
            var i = 0
            while i < 32, out.count < count { out.append(more[i]); i += 1 }
        }
        return out
    }
}

// MARK: Doorbell

/// One peer's bits on a Signal, and the notice that the peer has gone: ringing raises the ring bits, and the doorbell's death (its last
/// handle closed, or left by a domain that ended) raises the gone bits. The maker gives the handle away and closes its own.
public enum Doorbell {
    /// A doorbell on `signal` (it needs MANAGE); `ring` nonzero, `gone` disjoint from it. The handle has GRANT, INSPECT and RING.
    public static func create(signal: borrowing Handle, ring: UInt64, gone: UInt64) throws(Status) -> Handle {
        let r = sys(Call.doorbell, DoorbellOp.create, signal.raw, ring, gone)
        try r.check()
        return Handle(raw: r.r1)
    }
    /// Raises the doorbell's ring bits on its Signal (it needs RING); `revoked` once the Signal is gone.
    public static func ring(_ doorbell: borrowing Handle) throws(Status) { try sys(Call.doorbell, DoorbellOp.ring, doorbell.raw).check() }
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
    /// State (0 live, 1 dying, 2 dead: its memory and handles are given back), exit code (once it is dead), live threads.
    public static func info(_ domain: borrowing Handle) throws(Status) -> (state: UInt64, code: UInt64, threads: UInt64) {
        let r = sys(Call.domainInfo, domain.raw)
        try r.check()
        return (r.r1, r.r2, r.r3)
    }
    /// What it uses: how long its threads have held a core, in nanoseconds, and the pages of memory in its tables now, a page others map too among
    /// them (0 once it is dead).
    public static func usage(_ domain: borrowing Handle) throws(Status) -> (nanoseconds: UInt64, pages: UInt64) {
        let r = sys(Call.domainInfo, domain.raw, 1)
        try r.check()
        return (r.r1, r.r2)
    }
    /// Whose the memory in its tables is, in bytes: what it alone has mapped, and its share, in which a page that several places map is divided among
    /// them, so that all domains' shares add up to the memory in use. It takes a call for every 64 pages, and is of the moments of those calls.
    public static func memory(_ domain: borrowing Handle) throws(Status) -> (own: UInt64, share: UInt64) {
        var from: UInt64 = 0, own: UInt64 = 0, share: UInt64 = 0
        repeat {
            let r = sys(Call.domainInfo, domain.raw, 2, from)
            try r.check()
            own += r.r2 * 4096
            share += r.r3
            from = r.r1
        } while from != 0
        return (own, share)
    }
    /// Makes the domain's unfillable faults calls on `endpoint` (an Endpoint or Badge with CALL).
    public static func bindFaults(_ domain: borrowing Handle, to endpoint: borrowing Handle) throws(Status) {
        try sys(Call.faultBind, domain.raw, endpoint.raw).check()
    }
}

// MARK: Message

/// An IPC message: up to 32 words (256 bytes), the last `handleCount` (0 to 3) of them handles that travel with it (abi.h).
public struct Message {
    public static let capacity = 32
    var storage: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                  UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
    /// Words in use, the handles among them.
    public var count: Int = 0
    /// How many of the last words are handles.
    public var handleCount: Int = 0

    public init() {
        storage = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    public subscript(_ i: Int) -> UInt64 {
        get { withUnsafePointer(to: storage) { p in p.withMemoryRebound(to: UInt64.self, capacity: 32) { unsafe $0[i] } } }
        set { withUnsafeMutablePointer(to: &storage) { p in p.withMemoryRebound(to: UInt64.self, capacity: 32) { unsafe $0[i] = newValue } } }
    }

    /// The `words` argument of a call: the count in the low byte, the handles' count in bits 8 and 9.
    var wordsArgument: UInt64 { UInt64(count) | UInt64(handleCount) << 8 }
    mutating func address() -> UInt64 { withUnsafeMutablePointer(to: &storage) { UInt64(UInt(bitPattern: $0)) } }
    mutating func take(words value: UInt64) { count = Int(value & 0xffff_ffff); handleCount = Int((value >> 32) & 3) }
}

// MARK: Counter

// A counter two domains share: one page of Memory holding 64-bit words and a Signal whose bit i is raised after each add to word i.
// Fences and doorbells are counters (no call of their own). Whoever waits reads the word, and sleeps on the Signal while it is short;
// an add after the read raises the bit, so no add is missed. A Counter is two handles: `duplicate` gives the pair to send.

/// A mapped range of a Memory, unmapped when it goes.
public struct Mapping: ~Copyable {
    public let base: UInt64
    public let length: UInt64
    public var address: UnsafeMutableRawPointer { unsafe UnsafeMutableRawPointer(bitPattern: UInt(base))! }

    public init(_ memory: borrowing Handle, length: UInt64, writable: Bool = true) throws(Status) {
        let pages = (length + 4095) & ~4095
        base = try Memory.map(memory, length: pages, writable ? Prot.read | Prot.write : Prot.read)
        self.length = pages
    }

    /// Of a Memory another program gave (`Memory.map(shared:)`).
    public init(shared memory: borrowing Handle, length: UInt64, writable: Bool = true) throws(Status) {
        let pages = (length + 4095) & ~4095
        base = try Memory.map(shared: memory, length: pages, writable ? Prot.read | Prot.write : Prot.read)
        self.length = pages
    }

    /// Of a Window, a device's memory or registers (`Windows.map`), with the window's type.
    public init(window: borrowing Handle, length: UInt64, writable: Bool = true) throws(Status) {
        let pages = (length + 4095) & ~4095
        base = try Windows.map(window, length: pages, writable: writable)
        self.length = pages
    }

    /// Bytes stored at `offset`.
    public func write(_ bytes: [UInt8], at offset: Int) {
        var i = 0
        while i < bytes.count { store8(base + UInt64(offset + i), UInt64(bytes[i])); i += 1 }
    }

    /// An integer stored at `offset`, and one read from it, aligned or not. An offset past the mapping ends the program.
    public func store<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        precondition(offset >= 0 && offset + MemoryLayout<T>.size <= Int(length))
        unsafe address.storeBytes(of: value, toByteOffset: offset, as: T.self)
    }
    public func load<T: FixedWidthInteger>(_: T.Type, at offset: Int) -> T {
        precondition(offset >= 0 && offset + MemoryLayout<T>.size <= Int(length))
        return unsafe address.loadUnaligned(fromByteOffset: offset, as: T.self)
    }

    // (Counted off whatever the answer: a Window that ended took the mapping with it.)
    deinit {
        _ = sys(Call.vmUnmap, Process.own, base, length)
        Memory.mapped.wrappingSubtract(1, ordering: .relaxed)
    }
}

/// The two handles of a counter, to send.
public struct CounterHandles: ~Copyable {
    public var memory: Handle
    public var signal: Handle
    public init(memory: consuming Handle, signal: consuming Handle) { self.memory = memory; self.signal = signal }
    /// The two handles taken out (a field of another module's ~Copyable struct can't be consumed alone).
    public consuming func take(memory m: inout Handle?, signal s: inout Handle?) { m = .some(memory); s = .some(signal) }
}

public struct Counter: ~Copyable {
    let memory: Handle
    let signal: Handle
    let mapping: Mapping

    /// A new counter at 0.
    public static func create() throws(Status) -> Counter {
        let memory = try Memory.create(pages: 1)
        let signal = try Signal.create()
        return try Counter(memory: memory, signal: signal)
    }

    /// The counter these two handles are (a duplicate's, as sent); `invalid` for a Memory `Mapping(shared:)` refuses.
    public init(memory: consuming Handle, signal: consuming Handle) throws(Status) {
        mapping = try Mapping(shared: memory, length: 4096)
        self.memory = memory
        self.signal = signal
    }

    /// The counter a `waiter` pair is, to read and wait on; `add` and `set` are its maker's.
    public init(waiter memory: consuming Handle, signal: consuming Handle) throws(Status) {
        mapping = try Mapping(shared: memory, length: 4096, writable: false)
        self.memory = memory
        self.signal = signal
    }

    /// A pair of handles for someone who only waits: the page read only, the Signal without RAISE. (GRANT, which a handle needs to be sent.)
    public func waiter() throws(Status) -> CounterHandles {
        let m = try memory.duplicate(Rights.mapRead | Rights.grant)
        let s = try signal.duplicate(Rights.wait | Rights.grant)
        return CounterHandles(memory: m, signal: s)
    }

    /// Another pair of handles to the same counter.
    public func duplicate() throws(Status) -> CounterHandles {
        let rights = Rights.mapRead | Rights.mapWrite | Rights.grant
        let m = try memory.duplicate(rights)
        let s = try signal.duplicate(Rights.raise | Rights.wait | Rights.grant)
        return CounterHandles(memory: m, signal: s)
    }

    /// The value of word `index` (0 to 7); a counter used as a fence holds two: acquire (0) and release (1).
    public func read(_ index: Int = 0) -> Int64 { Int64(bitPattern: ath_load64(mapping.base + UInt64(index) * 8)) }

    /// Adds `n` and wakes whoever waits.
    public func add(_ n: Int64, index: Int = 0) throws(Status) {
        _ = ath_add64(mapping.base + UInt64(index) * 8, UInt64(bitPattern: n))
        try Signal.raise(signal, 1 << UInt64(index))
    }

    /// Sets the value (a writer that is the only one: a fence number) and wakes whoever waits.
    public func set(_ n: Int64, index: Int = 0) throws(Status) {
        store64(mapping.base + UInt64(index) * 8, UInt64(bitPattern: n))
        try Signal.raise(signal, 1 << UInt64(index))
    }

    /// Waits until the value is at least `value`; `deadline` (monotonic ns, 0 none) ends it with `timedOut`.
    public func wait(until value: Int64, index: Int = 0, deadline: Int64 = 0) throws(Status) {
        while read(index) < value {
            _ = try Signal.wait(signal, mask: 1 << UInt64(index), deadline: deadline == 0 ? 0 : UInt64(max(deadline, 2)))
        }
    }
}
