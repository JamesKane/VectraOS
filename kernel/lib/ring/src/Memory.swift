import Synchronization

/// An atomic operation's order. A struct, not an enum: an enum is Hashable whether asked or not,
/// and an exported hashValue pulls the stdlib's seeded hashing into an Embedded link (BM).
public struct Order: Equatable {
    public let raw: UInt8
    public static var relaxed: Order { Order(raw: 0) }
    public static var acquire: Order { Order(raw: 1) }
    public static var release: Order { Order(raw: 2) }
    public static var seqCst: Order { Order(raw: 3) }
    /// Read-modify-writes only: both.
    public static var acqRel: Order { Order(raw: 4) }
    public var isAcquire: Bool { raw == 1 || raw == 4 }
    public var isRelease: Bool { raw == 2 || raw == 4 }
}

/// What the ring does to shared memory (design/02 §3). Generic over it so that the model
/// checker (lib/check) can take every operation, and `NativeMemory` everywhere else.
/// Cursors and thresholds are 64-bit words; slot bytes are plain copies.
public protocol Memory {
    static func load(_ address: UnsafeRawPointer, _ order: Order) -> UInt64
    static func store(_ address: UnsafeMutableRawPointer, _ value: UInt64, _ order: Order)
    /// A full (sequentially consistent) fence: the one `R.6` names.
    static func fence()
    /// Slot bytes (or a header's), copied in or out. Not atomic.
    static func copy(_ to: UnsafeMutableRawPointer, _ from: UnsafeRawPointer, _ bytes: Int)
}

/// The hardware's atomics.
///
/// DECISION OPEN (CC-5): this rebinds the ring's words to `Atomic<UInt64>`, which relies on a
/// layout Swift does not promise. The alternative is a C header of atomic accessors. Settled
/// before the kernel takes this library; the spike's checker is indifferent to it.
public enum NativeMemory: Memory {
    @inline(__always)
    public static func load(_ address: UnsafeRawPointer, _ order: Order) -> UInt64 {
        let atomic = unsafe address.assumingMemoryBound(to: Atomic<UInt64>.self)
        switch order.raw {
        case 0: return unsafe atomic.pointee.load(ordering: .relaxed)
        case 1, 2: return unsafe atomic.pointee.load(ordering: .acquiring)
        default: return unsafe atomic.pointee.load(ordering: .sequentiallyConsistent)
        }
    }

    @inline(__always)
    public static func store(_ address: UnsafeMutableRawPointer, _ value: UInt64, _ order: Order) {
        let atomic = unsafe address.assumingMemoryBound(to: Atomic<UInt64>.self)
        switch order.raw {
        case 0: unsafe atomic.pointee.store(value, ordering: .relaxed)
        case 1, 2: unsafe atomic.pointee.store(value, ordering: .releasing)
        default: unsafe atomic.pointee.store(value, ordering: .sequentiallyConsistent)
        }
    }

    @inline(__always)
    public static func fence() { atomicMemoryFence(ordering: .sequentiallyConsistent) }

    @inline(__always)
    public static func copy(_ to: UnsafeMutableRawPointer, _ from: UnsafeRawPointer, _ bytes: Int) {
        unsafe to.copyMemory(from: from, byteCount: bytes)
    }
}
