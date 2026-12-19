// [BM] What the services' code asks of its runtime besides calls: a lock, a lock around a value, threads started from a closure, and the clocks.
// The lock is the floor's futex lock over a word the object owns; a thread's closure is boxed and handed to `startThread` (Floor.swift).

/// A futex lock (free 0, held 1, held and awaited 2): no call when it is not contended.
public final class Lock: @unchecked Sendable {
    let word: UInt64
    public init() {
        guard let p = malloc(8) else { word = 0; return }
        word = UInt64(UInt(bitPattern: p))
        store64(word, 0)
    }
    deinit { if word != 0 { free(UnsafeMutableRawPointer(bitPattern: UInt(word))) } }
    public func lock() { Sys.lock(word) }
    public func unlock() { Sys.unlock(word) }
    public func withLock<R, E: Error>(_ body: () throws(E) -> R) throws(E) -> R {
        lock()
        defer { unlock() }
        return try body()
    }
}

/// A value only one thread at a time may touch.
public final class Locked<Value>: @unchecked Sendable {
    let lock = Lock()
    var value: Value
    public init(_ value: Value) { self.value = value }
    public func withLock<R, E: Error>(_ body: (inout Value) throws(E) -> R) throws(E) -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

extension Clock {
    /// Nanoseconds on the counter (monotonic).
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

final class ThreadBody: @unchecked Sendable {
    let run: @Sendable () -> Void
    init(_ run: @escaping @Sendable () -> Void) { self.run = run }
}

nonisolated(unsafe) let threadBodyEntry: @convention(c) (UInt64) -> Void = { raw in
    let box = Unmanaged<ThreadBody>.fromOpaque(UnsafeRawPointer(bitPattern: UInt(raw))!).takeRetainedValue()
    box.run()
}

public enum Thread {
    /// Starts `body` on a thread of this domain (a stack of 16 pages); the thread's handle, which the caller may `release()`.
    public static func spawn(_ body: @escaping @Sendable () -> Void) throws(Status) -> Handle {
        let box = Unmanaged.passRetained(ThreadBody(body))
        let raw = UInt64(UInt(bitPattern: box.toOpaque()))
        let t = startThread(threadBodyEntry, raw, pages: 16)
        if t == 0 { box.release(); throw Status.noMemory }
        return Handle(raw: t)
    }
}
