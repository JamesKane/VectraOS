// [BM] The tree of waiting threads (core/ThreadTree.swift) against a sorted array: after every insertion and removal the order, the links, the heights
// and the balance are right, equal keys in the order they came; and a tree of every thread there can be is no taller than it says.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct ThreadTreeTests {
        /// Nothing but host memory: a frame for the top word, and one for each thread's record.
        static func world(_ n: Int) -> (top: UInt64, threads: [UInt64]) { Crucible.reset(); return (0x4000_0000, (1...n).map { 0x4000_0000 + UInt64($0) * 4096 }) }
        static func inOrder(_ tree: ThreadTree, _ top: UInt64) -> [UInt64] {
            var out: [UInt64] = [], t = tree.lowest(top, (0, 0))
            while t != 0, out.count < 10_000 { out.append(t); t = tree.next(t) }
            return out
        }

        @Test(arguments: [2, 10, 1000] as [UInt64]) func itAnswersAsASortedArrayDoes(keys: UInt64) {
            let (top, threads) = Self.world(120), tree = ThreadTree.byAddress
            var all: [(t: UInt64, k: (UInt64, UInt64))] = [], out = threads, bad = 0, rng = SystemRandomNumberGenerator()
            for step in 0..<6000 where bad == 0 {
                if !out.isEmpty, all.isEmpty || Int.random(in: 0..<120, using: &rng) >= (step / 1000 % 2 == 0 ? 30 : 90) {
                    let t = out.remove(at: Int.random(in: 0..<out.count, using: &rng)), k = (UInt64.random(in: 0..<keys, using: &rng), UInt64.random(in: 0..<2, using: &rng))
                    tree.insert(top, t, k)
                    all.insert((t, k), at: all.firstIndex { k < $0.k } ?? all.count)
                } else {
                    let i = Int.random(in: 0..<all.count, using: &rng)
                    tree.remove(top, all[i].t); out.append(all[i].t); all.remove(at: i)
                }
                if tree.check(top) < 0 || Self.inOrder(tree, top) != all.map(\.t) { bad += 1 }
                let k = (UInt64.random(in: 0..<keys, using: &rng), UInt64(1))
                if tree.lowest(top, k) != (all.first { !($0.k < k) }?.t ?? 0) { bad += 1 }
            }
            #expect(bad == 0)
        }

        /// 8175 threads, in the orders that make a plain tree a list: 19 levels at most, down to none.
        @Test(arguments: 0..<3) func aTreeOfEveryThreadIsLow(order: Int) {
            let n = 8175, (top, threads) = Self.world(n), tree = ThreadTree.byDeadline
            for (i, t) in threads.enumerated() { tree.insert(top, t, (order == 0 ? UInt64(i) : order == 1 ? UInt64(n - i) : 7, 0)) }
            let height = tree.check(top)
            #expect(height >= 13 && height <= 19)
            #expect(Self.inOrder(tree, top) == (order == 1 ? threads.reversed() : threads))
            for (i, t) in threads.enumerated() { tree.remove(top, t); if i % 1000 == 0 { #expect(tree.check(top) >= 0) } }
            #expect(Crucible.readWord(top) == 0)
        }
    }
}
