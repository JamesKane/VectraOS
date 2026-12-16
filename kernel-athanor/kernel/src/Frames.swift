// [BM] The kernel's frame store: what `lib/memory`'s `MemWorld` needs (milestone 5, S4's fault load).
// Frames are 4 KiB at `framesBase + f * 4096`; a frame's sharer count is one word in a table (the
// design's 16-byte record, 04 §2, is not built: S7 sized it, this spike needs only the count).
// Allocation follows 07 §5.2: a per-core MAGAZINE with no lock on the common path; the global stack
// (under the allocator lock) holds whole batches, pushed and popped in O(1) (the links are written and walked outside the lock), and fresh frames come from a bump word.
// Time spent waiting for the allocator lock is added to the core's lock-wait counter (S4).
import KernelC

let framesBase: UInt64 = ramBase + 0x2000_0000
let frameLimit: UInt64 = 131_072                       // 512 MiB: frames 1 ..< 131072 (frame 0 is "none")
let countsBase: UInt64 = ramBase + 0x1800_0000                   // one word per frame
let allocLockAddress: UInt64 = kdata + 0xD100
let allocBumpAddress: UInt64 = kdata + 0xD140          // next never-used frame (starts at 1)
let allocStackAddress: UInt64 = kdata + 0xD180         // top of the global free stack (frame number, 0 = empty)
let allocStackCount: UInt64 = kdata + 0xD1C0
let magCount: UInt64 = 0x240, magEntries: UInt64 = 0x280      // in the core block: a count, 64 x u32
let magCapacity: UInt64 = 64, magBatch: UInt64 = 32
let cAllocWaitTotal: UInt64 = 192                               // the run's total, copied when the client reports
let cAllocWait: UInt64 = 184                                   // lock wait inside the allocator (also added to cWait)

@inline(__always) func framePA(_ f: UInt32) -> UInt64 { framesBase + UInt64(f) << 12 }
@inline(__always) func countAddress(_ f: UInt32) -> UnsafeMutableRawPointer { unsafe raw(countsBase + UInt64(f) * 8) }

func allocLock(_ me: UInt64) {
    let t0 = arch_cntvct_fast()
    unsafe NativeWorld.lock(unsafe raw(allocLockAddress))
    let waited = arch_cntvct_fast() &- t0
    wr(cb(me) + cWait, rd(cb(me) + cWait) &+ waited)
    wr(cb(me) + cAllocWait, rd(cb(me) + cAllocWait) &+ waited)
}

enum KFrames: MemWorld {
    static var fanoutBits: Int { 9 }

    static func magazine(_ me: UInt64) -> UnsafeMutablePointer<UInt32> { unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(cb(me) + magEntries))! }

    static func alloc() -> UInt32 {
        let me = arch_core_index()
        var n = rd(cb(me) + magCount)
        if n == 0 {                                   // refill: one whole batch from the stack (O(1) under the lock), else fresh frames
            allocLock(me)
            let head = rd(allocStackAddress)
            if head != 0 {
                wr(allocStackAddress, rd(framePA(UInt32(truncatingIfNeeded: head)) + 8))      // word 1 of a batch's head links the next batch
                wr(allocStackCount, rd(allocStackCount) - magBatch)
            }
            unsafe NativeWorld.unlock(unsafe raw(allocLockAddress))
            var g = head                                    // the batch is this core's alone now: walk its chain (word 0) outside the lock
            while g != 0 { unsafe magazine(me)[Int(n)] = UInt32(truncatingIfNeeded: g); n += 1; g = rd(framePA(UInt32(truncatingIfNeeded: g))) }
            if n == 0 {
                let first = unsafe NativeWorld.fetchAdd(unsafe raw(allocBumpAddress), magBatch, .relaxed)
                var k: UInt64 = 0
                while k < magBatch && first + k < frameLimit { unsafe magazine(me)[Int(n)] = UInt32(first + k); n += 1; k += 1 }
            }
            if n == 0 { return 0 }
        }
        n -= 1
        let f = unsafe magazine(me)[Int(n)]
        wr(cb(me) + magCount, n)
        wr(countsBase + UInt64(f) * 8, 1)
        if rd(noZeroAddress) == 0 { arch_zero_page(framePA(f)) }          // (the control run skips it)
        return f
    }

    static func free(_ f: UInt32) {
        let me = arch_core_index()
        var n = rd(cb(me) + magCount)
        if n == magCapacity {                         // flush a batch: link it outside the lock, push its head under it
            var head: UInt64 = 0
            var k: UInt64 = 0
            while k < magBatch {
                n -= 1
                let g = unsafe magazine(me)[Int(n)]
                wr(framePA(g), head)                        // word 0: the next frame of this batch
                head = UInt64(g)
                k += 1
            }
            allocLock(me)
            wr(framePA(UInt32(truncatingIfNeeded: head)) + 8, rd(allocStackAddress))     // word 1 of the head: the next batch
            wr(allocStackAddress, head)
            wr(allocStackCount, rd(allocStackCount) + magBatch)
            unsafe NativeWorld.unlock(unsafe raw(allocLockAddress))
        }
        unsafe magazine(me)[Int(n)] = f
        wr(cb(me) + magCount, n + 1)
    }

    static func sharers(_ f: UInt32) -> UInt64 { unsafe NativeWorld.load(countAddress(f), .acquire) }
    static func addSharer(_ f: UInt32) { _ = unsafe NativeWorld.fetchAdd(countAddress(f), 1, .relaxed) }
    static func dropSharer(_ f: UInt32) -> Bool { unsafe NativeWorld.fetchAdd(countAddress(f), ~0, .acqRel) == 1 }
    static func load(_ f: UInt32, _ word: Int) -> UInt64 { rd(framePA(f) + UInt64(word) * 8) }
    static func store(_ f: UInt32, _ word: Int, _ value: UInt64) { wr(framePA(f) + UInt64(word) * 8, value) }
    static func copy(_ to: UInt32, _ from: UInt32) { arch_copy_page(framePA(to), framePA(from)) }
}

typealias KPages = Pages<KFrames, SoundIndex>

/// Frames handed out and not given back: fresh ones taken, less those sitting in a magazine or the
/// stack. Read only when no other core allocates.
func framesInUse(_ cores: UInt64) -> UInt64 {
    var free = rd(allocStackCount)
    var c: UInt64 = 0
    while c < cores { free += rd(cb(c) + magCount); c += 1 }
    let bump = rd(allocBumpAddress)
    return (bump < frameLimit ? bump : frameLimit) &- 1 &- free
}
