// [BM] A counter two domains share: one page of Memory holding a 64-bit word and a Signal whose bit 0 is raised after each add. Fences and
// doorbells are counters (design 03: a Memory word and a Signal; no new call). Whoever waits reads the word, and sleeps on the Signal while it
// is short; an add after the read raises the bit, so no add is missed. A Counter is two handles: `duplicate` gives the pair to send.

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

    /// Bytes stored at `offset`.
    public func write(_ bytes: [UInt8], at offset: Int) {
        var i = 0
        while i < bytes.count { store8(base + UInt64(offset + i), UInt64(bytes[i])); i += 1 }
    }

    deinit { _ = sys(Call.vmUnmap, Process.own, base, length) }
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

    /// The counter these two handles are (a duplicate's, as sent).
    public init(memory: consuming Handle, signal: consuming Handle) throws(Status) {
        mapping = try Mapping(memory, length: 4096)
        self.memory = memory
        self.signal = signal
    }

    /// Another pair of handles to the same counter.
    public func duplicate() throws(Status) -> CounterHandles {
        let rights = Rights.mapRead | Rights.mapWrite | Rights.grant
        let m = try memory.copy(rights)
        let s = try signal.copy(Rights.raise | Rights.wait | Rights.grant)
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

/// Sleeps until the monotonic time `deadline` (ns).
public func sleep(until deadline: Int64) {
    var word: UInt64 = 0
    while Clock.monotonic() < deadline {
        _ = sys(Call.addrWait, address(of: &word), 0, UInt64(max(deadline, 2)), 0)
    }
}

extension Process {
    /// Says why this program can't go on, and ends it.
    public static func fail(_ why: String) -> Never {
        Log.write(why + "\n")
        exit(1)
    }
}
