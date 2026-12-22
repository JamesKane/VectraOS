// [BM] The ids address spaces are told apart by in a core's cached translations (kernel/core/AddressSpaceIds.swift): how many there are, that
// one is given again after its address space's end, and never before every core has dropped what it cached under it.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct AddressSpaceIdsTests {
        /// A record of its own, in host memory.
        final class Record {
            let at = UnsafeMutableRawPointer.allocate(byteCount: AddressSpaceIds.words * 8, alignment: 64)
            init() { unsafe at.initializeMemory(as: UInt64.self, repeating: 0, count: AddressSpaceIds.words) }
            deinit { unsafe at.deallocate() }
            func take(_ limit: UInt64 = AddressSpaceIds.capacity) -> UInt64? { unsafe AddressSpaceIds.take(at, limit: limit) }
            func giveBack(_ id: UInt64) { unsafe AddressSpaceIds.giveBack(at, id) }
            func retire(_ id: UInt64, flush: () -> Void = {}, release: () -> Void = {}) { unsafe AddressSpaceIds.retire(at, id, flush: flush, release: release) }
            func takeAll(_ limit: UInt64) -> [UInt64] { var out: [UInt64] = []; while let id = take(limit) { out.append(id) }; return out }
        }

        @Test func theRecordIsAsLongAsItSays() {
            #expect(MemoryLayout<AddressSpaceIds>.size == AddressSpaceIds.words * 8)
            #expect(AddressSpaceIds.capacity == UInt64(AddressSpaceIds.words - 1) * 64)
        }

        /// 8-bit ids and the most the record holds: each id once, 0 (the boot tables') never, then none until one comes back.
        @Test(arguments: [256, AddressSpaceIds.capacity]) func everyIdIsGivenOnceAndThenNone(limit: UInt64) {
            let r = Record()
            #expect(r.takeAll(limit) == Array(1..<limit))
            #expect(r.take(limit) == nil)
            r.retire(77)
            #expect(r.take(limit) == 77 && r.take(limit) == nil)
            r.giveBack(limit - 1); r.giveBack(64)
            #expect(r.take(limit) == 64 && r.take(limit) == limit - 1 && r.take(limit) == nil)
        }

        /// There is one for every domain the arena can hold, and room beside them.
        @Test func moreIdsThanDomains() {
            _ = KernelTests.boot()
            #expect(AddressSpaceIds.capacity > Arena.capacity(Kernel.arena(.domain)) + 512)
        }

        @Test func aMachineMayStartDomainsForEver() {
            let r = Record()
            var live: [UInt64] = [], wrong = 0
            for n in 0..<20_000 {
                guard let id = r.take(256) else { wrong += 1; break }
                if id == 0 || live.contains(id) { wrong += 1 }
                live.append(id)
                if live.count > 200 { r.retire(live.remove(at: n % live.count)) }
            }
            #expect(wrong == 0)
        }

        /// Four cores that remember every id they ran under until they are told to drop it, as a TLB may. An address space ends once no core is on
        /// it; while the flush and the release of its tables go on, another core takes every id left, and does not get this one.
        @Test func anIdIsNotReusedBeforeTheFlushAndTheTablesEnd() {
            let r = Record()
            var cached: [Set<UInt64>] = Array(repeating: [], count: 4), steps: [String] = [], stale = 0
            func start() -> UInt64 {
                let id = r.take(256)!
                for c in cached where c.contains(id) { _ = c; stale += 1 }
                return id
            }
            let a = start(), b = start()
            for c in 0..<4 { cached[c].insert(a) }
            cached[2].insert(b)
            r.retire(a, flush: {
                steps.append("flush")
                let others = r.takeAll(256)
                #expect(others.count == 253 && !others.contains(a))
                for id in others { r.giveBack(id) }
                for c in 0..<4 { cached[c].remove(a) }
            }, release: {
                steps.append("release")
                let next = start()
                #expect(next != a)
                r.giveBack(next)
            })
            #expect(steps == ["flush", "release"])
            #expect(start() == a && stale == 0)
        }

        /// Two cores make and end address spaces at once: no id is two address spaces' at the same time.
        @Test func twoCoresNeverHoldTheSameId() {
            let r = Record(), limit: UInt64 = 8                                             // few, so the two meet, and run out
            let owners = UnsafeMutablePointer<UInt64>.allocate(capacity: 8), wrong = UnsafeMutablePointer<UInt64>.allocate(capacity: 1)
            unsafe owners.initialize(repeating: 0, count: 8); unsafe wrong.initialize(to: 0)
            defer { unsafe owners.deallocate(); unsafe wrong.deallocate() }
            Cores.two { _ in
                var mine: [UInt64] = []
                for n in 0..<20_000 {
                    if n % 7 < 4, let id = r.take(limit) {
                        if unsafe NativeWorld.exchange(owners + Int(id), 1, .seqCst) != 0 { _ = unsafe NativeWorld.fetchAdd(wrong, 1, .seqCst) }
                        mine.append(id)
                    } else if !mine.isEmpty {
                        let id = mine.remove(at: n % mine.count)
                        r.retire(id, flush: { unsafe NativeWorld.store(owners + Int(id), 0, .seqCst) })
                    }
                }
                for id in mine { r.retire(id, flush: { unsafe NativeWorld.store(owners + Int(id), 0, .seqCst) }) }
            }
            #expect(unsafe wrong.pointee == 0)
            #expect(r.takeAll(limit) == Array(1..<limit))
        }
    }
}
