// [BM] A signal's raise that drops the lock between waiters, on the model checker: two raises, a waiter that times out and one that comes, in every
// order. Checked: when all are done no waiter sleeps whose bits are set, each raised bit was given once or is still there, and every raiser got
// through; and that each rule of the walk is needed for it.
//
// Restated from the kernel, not run from it: Signals.raise, wait and takeOut (core/Signal.swift), with one waiter looked at before the lock drops.
// Three sleep as it begins: the first wants bit 0, the second bits 0 and 1, the third bits 1 and 2. The raises are of one bit each.
import ModelCheck
import Testing

enum Raise {
    enum Flaw { case none, walkStaysAtTheGone, newOnesNotSeen, noTakeOver, goneNotCounted }
    enum Act { case raise(UInt64), leave(Int), come(mask: UInt64) }
    static let lock = 0, bits = 1, first = 2, at = 3, raise = 4, left = 5, count = 6, bell = 7, waiters = 8
    static let next = 0, seen = 1, mask = 2, asleep = 3, got = 4, words = waiters + 5 * 5              // waiters 1 to 4, five words each; 0 is none
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    nonisolated(unsafe) static var flaw = Flaw.none

    static func get(_ at: Int) -> UInt64 { Checker.observe(mem[at]); return mem[at] }
    static func of(_ w: Int, _ k: Int) -> Int { waiters + w * 5 + k }
    static func take() {
        while true {
            Checker.step("lock?")
            if get(lock) == 0 { mem[lock] = 1; return }
            Checker.kernelWaitAbove(0, Int64(get(bell)))
        }
    }
    static func give() { Checker.step("unlock"); mem[lock] = 0; mem[bell] += 1; Checker.kernelAdd(0) }
    static func remove(_ w: Int) {
        if mem[first] == UInt64(w) { mem[first] = mem[of(w, next)] }
        for v in 1...4 where mem[of(v, asleep)] == 1 && mem[of(v, next)] == UInt64(w) { mem[of(v, next)] = mem[of(w, next)] }
        mem[of(w, asleep)] = 0; mem[count] -= 1
    }
    static func push(_ w: Int, mask m: UInt64) {
        if get(first) == 0 { mem[first] = UInt64(w) } else {
            var v = Int(mem[first])
            while mem[of(v, next)] != 0 { v = Int(mem[of(v, next)]) }
            mem[of(v, next)] = UInt64(w)
        }
        mem[of(w, next)] = 0; mem[of(w, mask)] = m; mem[of(w, asleep)] = 1; mem[count] += 1
        mem[of(w, seen)] = flaw == .newOnesNotSeen ? 0 : mem[raise]
    }

    static func act(_ a: Act) {
        switch a {
        case .raise(let b): raise(b)
        case .leave(let w):
            take()
            if get(of(w, asleep)) == 1 {
                if flaw != .walkStaysAtTheGone, mem[at] == UInt64(w) { mem[at] = mem[of(w, next)] }
                if flaw != .goneNotCounted, mem[left] != 0, mem[of(w, seen)] != mem[raise] { mem[left] -= 1 }
                remove(w)
            }
            give()
        case .come(let m):
            take()
            let its = get(bits) & m
            if its != 0 { mem[bits] &= ~its; mem[of(4, got)] = its } else { push(4, mask: m) }
            give()
        }
    }
    static func raise(_ b: UInt64) {
        take()
        mem[bits] |= b
        if flaw == .noTakeOver, get(left) != 0 { give(); return }
        if get(left) == 0 { mem[at] = mem[first] }
        mem[raise] += 1; mem[left] = mem[count]
        let mine = mem[raise]
        while true {
            if mem[left] != 0, mem[bits] != 0 {
                var w = Int(mem[at])
                if w == 0 || mem[of(w, seen)] == mine { w = Int(mem[first]) }
                Checker.expect(w != 0 && mem[of(w, asleep)] == 1, "the walk stands at a waiter that is gone")
                if w == 0 || mem[of(w, asleep)] != 1 { mem[left] = 0 } else {
                    Checker.expect(mem[of(w, seen)] != mine, "a raise looks at a waiter twice")
                    mem[at] = mem[of(w, next)]; mem[left] -= 1; mem[of(w, seen)] = mine
                    let its = mem[bits] & mem[of(w, mask)]
                    if its != 0 { mem[bits] &= ~its; mem[of(w, got)] = its; remove(w) }
                }
            }
            if mem[bits] == 0 { mem[left] = 0 }
            let done = mem[left] == 0
            give()
            if done { return }
            take()
            if get(raise) != mine { give(); return }
        }
    }
}

extension Models {
@Suite struct RaiseModel {
    static func check(_ acts: [Raise.Act], _ flaw: Raise.Flaw = .none) -> Checker.Result {
        Raise.flaw = flaw
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: Raise.words * 8, alignment: 8)
        defer { region.deallocate() }
        Raise.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let model = Checker.Model(
            name: "a raise that drops the lock", regions: [region], counters: 1,
            reset: {
                let m = Raise.mem!, f = Raise.flaw
                for i in 0..<Raise.words { m[i] = 0 }
                Raise.flaw = .none
                for (w, mask) in [(1, 1), (2, 3), (3, 6)] as [(Int, UInt64)] {
                    m[Raise.of(w, Raise.next)] = w < 3 ? UInt64(w + 1) : 0
                    m[Raise.of(w, Raise.mask)] = mask; m[Raise.of(w, Raise.asleep)] = 1
                }
                m[Raise.first] = 1; m[Raise.count] = 3
                Raise.flaw = f
            },
            threads: acts.map { a in { Raise.act(a) } },
            final: { done, _ in
                let m = Raise.mem!
                if !done.allSatisfy({ $0 }) { return "a core never got through" }
                var given: UInt64 = 0
                for w in 1...4 {
                    if m[Raise.of(w, Raise.asleep)] == 1, m[Raise.bits] & m[Raise.of(w, Raise.mask)] != 0 { return "waiter \(w) sleeps on, its bit set" }
                    if given & m[Raise.of(w, Raise.got)] != 0 { return "a bit is given twice" }
                    given |= m[Raise.of(w, Raise.got)]
                }
                var raised: UInt64 = 0
                for case .raise(let b) in acts { raised |= b }
                if given & m[Raise.bits] != 0 || given | m[Raise.bits] != raised { return "a raise is lost" }
                return m[Raise.left] == 0 ? nil : "the walk is left standing"
            })
        return Checker.check(model)
    }

    @Test func noWaiterSleepsOnWithItsBitSet() {
        let machines: [(String, [Raise.Act])] = [
            ("two raises", [.raise(1), .raise(2)]), ("two raises for the last", [.raise(2), .raise(4)]), ("two raises and the first leaves", [.raise(2), .raise(1), .leave(1)]),
            ("two raises and the second leaves", [.raise(2), .raise(1), .leave(2)]), ("two raises and the last leaves", [.raise(2), .raise(1), .leave(3)]),
            ("two raises and one comes", [.raise(2), .raise(1), .come(mask: 1)]), ("three raises", [.raise(4), .raise(1), .raise(2)]),
            ("a raise, one leaves and one comes", [.raise(2), .leave(2), .come(mask: 2)])]
        for (name, acts) in machines {
            let result = Self.check(acts)
            #expect(result.ok, "\(name): \(result.failure ?? "")")
            #expect(result.finals > 0, "\(name): no execution ended")
        }
    }

    @Test func eachRuleIsNeeded() {
        let broken: [(Raise.Flaw, [Raise.Act], String)] = [
            (.walkStaysAtTheGone, [.raise(2), .leave(2)], "that is gone"),
            (.newOnesNotSeen, [.raise(4), .come(mask: 8), .leave(4)], "sleeps on"),
            (.noTakeOver, [.raise(8), .raise(1)], "sleeps on"),
            (.goneNotCounted, [.raise(8), .leave(3)], "twice")]
        for (flaw, acts, why) in broken {
            let failure = Self.check(acts, flaw).failure
            #expect(failure != nil && (why.isEmpty || failure!.contains(why)), "\(flaw): \(failure ?? "nothing found")")
        }
    }
}
}
