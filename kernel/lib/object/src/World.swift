import Synchronization
#if canImport(AthRing)
import AthRing  // (a separate module for the host; one module in the kernel, DF-5)
#endif

/// What pins and teardown do to shared words and to the kernel (VF-11): generic over it so the
/// checker can take every operation. Each access names its memory order, and the checker
/// holds the code to them (spike S2, Q14). `.relaxed`, `.acquire`, `.release` and `.acqRel`
/// (a read-modify-write); a kernel call (`signal`, and the sleep that follows) is a full barrier.
public protocol World {
    static func load(_ a: UnsafeRawPointer, _ o: Order) -> UInt64
    static func store(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order)
    /// Wrapping add; returns the OLD value. One AMO (CC-2).
    static func fetchAdd(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64
    static func exchange(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64
    /// Atomic maximum; returns the OLD value. One AMO on RISC-V (`amomax`; signed, so values stay
    /// below 2^63), `ldumax` on arm64 with LSE, a compare-exchange on x86 and on arm64 without it.
    static func fetchMax(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64
    /// The one object lock (07 §5.2): acquire on lock, release on unlock. Not held across a step.
    static func lock(_ a: UnsafeMutableRawPointer)
    static func unlock(_ a: UnsafeMutableRawPointer)
    /// Wakes the sleepers on doorbell `n`.
    static func signal(_ doorbell: Int)
    /// Part 2 of destroy, for the object itself (D8 follow-up): runs once per death, after the last pin is gone and before the slot
    /// is poisoned, so the object's data word is still its own. The kernel releases what the object holds here (a Memory
    /// object's pages). It runs on whichever core dropped the last pin, so it takes no lock a pinner may hold.
    static func scrub(_ slot: UnsafeMutableRawPointer)
}
extension World {
    @inline(__always) public static func scrub(_ slot: UnsafeMutableRawPointer) {}
}

/// The hardware's atomics. `signal` is the kernel's job and does nothing here.
public enum NativeWorld: World {
    @inline(__always) public static func load(_ a: UnsafeRawPointer, _ o: Order) -> UInt64 {
        let atomic = unsafe a.assumingMemoryBound(to: Atomic<UInt64>.self)
        switch o.raw {
        case 0: return unsafe atomic.pointee.load(ordering: .relaxed)
        case 1, 2, 4: return unsafe atomic.pointee.load(ordering: .acquiring)
        default: return unsafe atomic.pointee.load(ordering: .sequentiallyConsistent)
        }
    }
    @inline(__always) public static func store(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) {
        let atomic = unsafe a.assumingMemoryBound(to: Atomic<UInt64>.self)
        switch o.raw {
        case 0: unsafe atomic.pointee.store(v, ordering: .relaxed)
        case 1, 2, 4: unsafe atomic.pointee.store(v, ordering: .releasing)
        default: unsafe atomic.pointee.store(v, ordering: .sequentiallyConsistent)
        }
    }
    @inline(__always) public static func fetchAdd(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64 {
        let atomic = unsafe a.assumingMemoryBound(to: Atomic<UInt64>.self)
        switch o.raw {
        case 0: return unsafe atomic.pointee.wrappingAdd(v, ordering: .relaxed).oldValue
        case 1: return unsafe atomic.pointee.wrappingAdd(v, ordering: .acquiring).oldValue
        case 2: return unsafe atomic.pointee.wrappingAdd(v, ordering: .releasing).oldValue
        case 4: return unsafe atomic.pointee.wrappingAdd(v, ordering: .acquiringAndReleasing).oldValue
        default: return unsafe atomic.pointee.wrappingAdd(v, ordering: .sequentiallyConsistent).oldValue
        }
    }
    @inline(__always) public static func exchange(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64 {
        let atomic = unsafe a.assumingMemoryBound(to: Atomic<UInt64>.self)
        switch o.raw {
        case 0: return unsafe atomic.pointee.exchange(v, ordering: .relaxed)
        case 1: return unsafe atomic.pointee.exchange(v, ordering: .acquiring)
        case 2: return unsafe atomic.pointee.exchange(v, ordering: .releasing)
        case 4: return unsafe atomic.pointee.exchange(v, ordering: .acquiringAndReleasing)
        default: return unsafe atomic.pointee.exchange(v, ordering: .sequentiallyConsistent)
        }
    }
    @inline(__always) public static func fetchMax(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64 {
        let atomic = unsafe a.assumingMemoryBound(to: Atomic<UInt64>.self)
        switch o.raw {
        case 0: return unsafe atomic.pointee.max(v, ordering: .relaxed).oldValue
        case 1: return unsafe atomic.pointee.max(v, ordering: .acquiring).oldValue
        case 2: return unsafe atomic.pointee.max(v, ordering: .releasing).oldValue
        case 4: return unsafe atomic.pointee.max(v, ordering: .acquiringAndReleasing).oldValue
        default: return unsafe atomic.pointee.max(v, ordering: .sequentiallyConsistent).oldValue
        }
    }
    public static func lock(_ a: UnsafeMutableRawPointer) {
        while unsafe exchange(a, 1, .acquire) != 0 {}
    }
    @inline(__always) public static func unlock(_ a: UnsafeMutableRawPointer) { unsafe store(a, 0, .release) }
    @inline(__always) public static func signal(_ doorbell: Int) {}
}
