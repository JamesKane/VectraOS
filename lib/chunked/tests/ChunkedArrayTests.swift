import ChunkedArray
import Testing

/// Memory that counts its blocks and fails the allocation it is told to,
/// as the kernel's HeapFaults does. Tests run one at a time on it.
enum TestMemory: ChunkMemory {
    nonisolated(unsafe) static var live = 0
    nonisolated(unsafe) static var largest = 0
    /// Allocations until one fails (nil: none fails).
    nonisolated(unsafe) static var failAfter: Int? = nil

    static func allocate(bytes: Int) -> UnsafeMutableRawPointer? {
        if let n = failAfter {
            if n == 0 { return nil }
            failAfter = n - 1
        }
        precondition(bytes > 0 && bytes & (bytes - 1) == 0 && bytes <= ChunkedArrays.pageSize)
        live += 1
        largest = max(largest, bytes)
        let block = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: min(bytes, 4096))
        // Garbage, as a kernel block may hold: the array must not read it.
        block.initializeMemory(as: UInt8.self, repeating: 0xA5, count: bytes)
        return block
    }

    static func free(_ block: UnsafeMutableRawPointer, bytes: Int) {
        live -= 1
        block.deallocate()
    }

    static func reset() {
        live = 0
        largest = 0
        failAfter = nil
    }
}

struct Wide: BitwiseCopyable, Equatable {
    var a: UInt64, b: UInt64, c: UInt64, d: UInt64, e: UInt64, f: UInt64  // 48 bytes, as a mapping's
}

// The array is ~Copyable: #expect gets locals computed from it.
@Suite(.serialized)
struct ChunkedArrayTests {
    typealias Words = ChunkedArray<UInt64, TestMemory>

    @Test func appendsPastManyPagesWithoutALargerBlock() {
        TestMemory.reset()
        do {
            var a = Words()
            // Past one directory: 512 leaves of 512 words, and more.
            let n = 512 * 512 + 1000
            var appended = true
            for i in 0..<n where !a.append(UInt64(i)) { appended = false }
            #expect(appended)
            let count = a.count
            #expect(count == n)
            var ok = true
            for i in 0..<n where a[i] != UInt64(i) { ok = false }
            #expect(ok)
            #expect(TestMemory.largest <= ChunkedArrays.pageSize)
        }
        #expect(TestMemory.live == 0)
    }

    @Test func smallArraysStaySmall() {
        TestMemory.reset()
        do {
            var a = Words()
            for i in 0..<20 { _ = a.append(UInt64(i)) }
            #expect(TestMemory.live == 1 && TestMemory.largest == 256)
            let capacity = a.capacity
            #expect(capacity == 32)
        }
        #expect(TestMemory.live == 0)
    }

    @Test func insertAndRemoveKeepOrderAcrossLeaves() {
        TestMemory.reset()
        do {
            var a = ChunkedArray<Wide, TestMemory>()
            var model: [UInt64] = []
            // Sorted inserts at the front, the middle and the end, as an
            // address space's mappings.
            var inserted = true
            for i in 0..<700 {
                let key = UInt64((i * 7919) % 1000)
                var at = 0
                while at < a.count, a[at].a < key { at += 1 }
                if !a.insert(Wide(a: key, b: 0, c: 0, d: 0, e: 0, f: UInt64(i)), at: at) { inserted = false }
                model.insert(key, at: at)
            }
            #expect(inserted)
            for i in stride(from: 600, through: 0, by: -97) {
                let removed = a.remove(at: i).a
                #expect(removed == model.remove(at: i))
            }
            let count = a.count
            #expect(count == model.count)
            var same = true
            for i in 0..<a.count where a[i].a != model[i] { same = false }
            #expect(same)
            while let last = a.popLast() { #expect(last.a == model.removeLast()) }
            let empty = a.isEmpty
            #expect(empty)
        }
        #expect(TestMemory.live == 0)
    }

    /// Allocations fail in turn as the array grows: each failure leaves the
    /// array as it was, and the next try goes on.
    @Test func everyFailureLeavesTheArrayWhole() {
        TestMemory.reset()
        do {
            var a = Words()
            var failures = 0
            var whole = true
            var step = 0
            while a.count < 512 * 3 + 7 {
                TestMemory.failAfter = step % 3
                let before = a.count
                if a.insert(UInt64(before), at: 0) {
                    if a.count != before + 1 { whole = false }
                } else {
                    failures += 1
                    if a.count != before { whole = false }
                }
                step += 1
            }
            TestMemory.failAfter = nil
            #expect(failures > 0)
            #expect(whole)
            var ok = true
            for i in 0..<a.count where a[i] != UInt64(a.count - 1 - i) { ok = false }
            #expect(ok)
        }
        #expect(TestMemory.live == 0)
    }

    @Test func reserveMeansNoAllocation() {
        TestMemory.reset()
        do {
            var a = Words()
            let reserved = a.reserve(2048)  // four whole leaves
            #expect(reserved)
            TestMemory.failAfter = 0
            var inserted = true
            for i in 0..<2048 where !a.insert(UInt64(i), at: a.count / 2) { inserted = false }
            #expect(inserted)
            let refused = !a.append(0)
            let count = a.count
            #expect(refused && count == 2048)
            TestMemory.failAfter = nil
        }
        #expect(TestMemory.live == 0)
    }

    @Test func makeAndRemoveAll() {
        TestMemory.reset()
        var a = Words.make(repeating: 9, count: 3000)!
        let made = a.count == 3000 && a[2999] == 9
        #expect(made)
        a.removeAll()
        let empty = a.isEmpty
        #expect(empty && TestMemory.live == 0)
        TestMemory.failAfter = 1
        var failed = false
        switch Words.make(repeating: 1, count: 3000) {
        case .none: failed = true
        case .some: break
        }
        #expect(failed)
        TestMemory.failAfter = nil
        #expect(TestMemory.live == 0)
    }
}
