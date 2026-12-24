// [BM] A list of waiting threads against an array that does the same: after every step the links agree both ways, and a thread is said to be in the
// list exactly while it is.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct ThreadListTests {
        @Test func aListKeepsItsOrderAndItsLinks() throws {
            _ = KernelTests.boot()
            let owner = FrameTable.alloc()!, lists = [owner + 8, owner + 40], threads = (0..<12).map { _ in FrameTable.alloc()! }
            var model: [[UInt64]] = [[], []], rng = SystemRandomNumberGenerator()
            for _ in 0..<4000 {
                let k = Int.random(in: 0..<2, using: &rng), t = threads.randomElement(using: &rng)!
                if let its = model.firstIndex(where: { $0.contains(t) }) {
                    if Bool.random(using: &rng) { ThreadList.remove(lists[its], t); model[its].removeAll { $0 == t } }
                    else { #expect(ThreadList.pop(lists[k]) == (model[k].first ?? 0)); if !model[k].isEmpty { model[k].removeFirst() } }
                } else { ThreadList.push(lists[k], t); model[k].append(t) }
                for j in 0..<2 {
                    var seen: [UInt64] = [], x = ThreadList.first(lists[j]), before: UInt64 = 0
                    while x != 0, seen.count < 13 {
                        #expect(Crucible.readWord(x + 154 * 8) == before)
                        seen.append(x); before = x; x = ThreadList.next(x)
                    }
                    #expect(seen == model[j] && Crucible.readWord(lists[j] + 8) == (model[j].last ?? 0))
                    #expect(threads.allSatisfy { ThreadList.holds(lists[j], $0) == model[j].contains($0) })
                }
            }
        }
    }
}
