// SPDX-License-Identifier: BSD-3-Clause

// A lock over futexes, the kernel's waiting on a word in memory (addr_wait
// and addr_wake): free and uncontended locks cost an atomic each way and no
// call. The word is 0 (free), 1 (held) or 2 (held, and someone may be
// waiting), the classic three-state design (Drepper, "Futexes Are Tricky",
// mutex 3): an unlock that finds 2 wakes one waiter, and a waiter marks the
// word 2 before it sleeps, so no wakeup is lost.

/// A futex lock. Its word is on the heap, so the lock may move.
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

/// addr_wait and addr_wake: waiting on a 32-bit word in memory, for locks
/// and the like built in user space.
public enum Futex {
    /// Sleeps while the word at `address` holds `current`, until a wake or
    /// `deadline` (monotonic ns; 0 for none). `wouldBlock` if it already
    /// holds something else, `timedOut` past the deadline.
    public static func wait(_ address: UnsafeMutablePointer<UInt32>, current: UInt32, deadline: Int64 = 0) throws(Status) {
        try sys(Call.addrWait, UInt64(UInt(bitPattern: address)), UInt64(current), UInt64(max(deadline, 0)), 0).check()
    }

    /// Wakes up to `count` threads waiting on `address`; how many woke.
    @discardableResult
    public static func wake(_ address: UnsafeMutablePointer<UInt32>, count: Int) -> Int {
        Int(sys(Call.addrWake, UInt64(UInt(bitPattern: address)), UInt64(count)).r1)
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
