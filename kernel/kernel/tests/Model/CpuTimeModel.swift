// [BM] A domain's CPU time (core/CpuTime.swift, the file the kernel compiles) on the model checker: threads that run, stop and end while others ask for the
// sum, in every order. Checked: no reading is more than the threads have held a core for, none is less than one given out before, and at the
// end the domain has all of it. A thread holds its core until its stop is stored.
//
// The checker's memory is sequentially consistent, so what the orders are for isn't shown. Restated here: that a thread runs on one core at a time and ends
// after its last stop (Scheduler.pickNext and leave, Threads.ended).
@testable import AthanorCore
import ModelCheck
import Testing

enum Timed: CpuTimeWorld {
    static let clock = 0, ended = 1, told = 2, most = 3, ran = 4, since = 6, held = 8, exact = 10, words = 11      // two threads: ran, since, held
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    static func get(_ at: Int) -> UInt64 { Checker.observe(mem[at]); return mem[at] }

    static func now() -> UInt64 { Checker.step("clock"); mem[clock] += 1; return get(clock) }
    static func ran(_ t: UInt64) -> UInt64 { Checker.step("thread \(t)?"); return get(ran + Int(t)) }
    static func setRan(_ t: UInt64, _ v: UInt64) {
        Checker.step("thread \(t) = \(Int64(bitPattern: v))")
        mem[ran + Int(t)] = v
        if v >> 63 == 0 { mem[held + Int(t)] += mem[clock] - mem[since + Int(t)]; mem[since + Int(t)] = 0 }
    }
    static func takeRan(_ t: UInt64) -> UInt64 { Checker.step("take thread \(t)"); let v = get(ran + Int(t)); mem[ran + Int(t)] = 0; return v }
    static func ended(_ d: UInt64) -> UInt64 { Checker.step("ended?"); return get(ended) }
    static func addEnded(_ d: UInt64, _ v: UInt64) { Checker.step("ended += \(v)"); mem[ended] += v }
    static func raiseTold(_ d: UInt64, _ v: UInt64) -> UInt64 { Checker.step("told"); let old = get(told); mem[told] = max(old, v); return old }

    /// How long the threads have held a core by now, at the most.
    static func bound() -> UInt64 { (0..<2).reduce(0) { $0 + mem[held + $1] + (mem[since + $1] == 0 ? 0 : mem[clock] - mem[since + $1]) } }
}

extension Models {
@Suite struct CpuTimeModel {
    enum Flaw { case none, clockLast, endedLast, addedFirst, notTold }
    enum Actor { case runs(UInt64, times: Int), asks(Int) }
    typealias T = CpuTime<Timed>

    static func total(_ flaw: Flaw, _ threads: UInt64) -> UInt64 {
        func each(_ body: (UInt64) -> Void) { var t: UInt64 = 0; while t < threads { body(t); t += 1 } }
        if flaw == .none || flaw == .addedFirst { return T.total(0, threads: each) }
        var words: [UInt64] = [], sum = flaw == .endedLast ? 0 : Timed.ended(0), now = flaw == .clockLast ? 0 : Timed.now()
        each { words.append(Timed.ran($0)) }
        if flaw == .clockLast { now = Timed.now() }
        if flaw == .endedLast { sum = Timed.ended(0) }
        for w in words { let v = w >> 63 != 0 ? w &+ now : w; if v >> 63 == 0 { sum += v } }
        return flaw == .notTold ? sum : max(Timed.raiseTold(0, sum), sum)
    }
    static func act(_ what: Actor, _ flaw: Flaw, _ threads: UInt64) {
        switch what {
        case .runs(let t, let times):
            for _ in 0..<times {
                let from = Timed.now()
                Timed.mem[Timed.since + Int(t)] = from
                T.begins(t, at: from)
                let to = Timed.now()
                Timed.mem[Timed.exact] += to - from
                T.stops(t, at: to)
            }
            if flaw == .addedFirst { let v = Timed.ran(t); Timed.addEnded(0, v); _ = Timed.takeRan(t) } else { T.ends(t, in: 0) }
        case .asks(let times):
            for _ in 0..<times {
                Checker.step("asks")
                let before = Timed.get(Timed.most), v = total(flaw, threads)
                Checker.expect(v >= before, "\(v) told after \(before)")
                Checker.expect(v <= Timed.bound(), "\(v) told, and the threads had a core for \(Timed.bound())")
                Timed.mem[Timed.most] = max(Timed.mem[Timed.most], v)
            }
        }
    }
    static func check(_ actors: [Actor], _ flaw: Flaw = .none) -> Checker.Result {
        let mem = UnsafeMutableRawBufferPointer.allocate(byteCount: Timed.words * 8, alignment: 64)
        defer { mem.deallocate() }
        Timed.mem = mem.bindMemory(to: UInt64.self).baseAddress!
        let threads = UInt64(actors.filter { if case .runs = $0 { true } else { false } }.count)
        return Checker.check(Checker.Model(
            name: "cpu time", regions: [mem], counters: 0,
            reset: { for w in 0..<Timed.words { Timed.mem[w] = 0 } },
            threads: actors.map { what in { act(what, flaw, threads) } },
            final: { done, _ in
                if !done.allSatisfy({ $0 }) { return "someone waits for ever" }
                if Timed.mem[Timed.ended] != Timed.mem[Timed.exact] { return "the domain has \(Timed.mem[Timed.ended]) of \(Timed.mem[Timed.exact])" }
                return Timed.mem[Timed.ran] | Timed.mem[Timed.ran + 1] == 0 ? nil : "an ended thread has time"
            }))
    }

    @Test func aReadingIsNeverTooMuchAndNeverLessThanBefore() {
        let machines: [(String, [Actor])] = [
            ("a thread and two readings", [.runs(0, times: 2), .asks(2)]),
            ("two threads", [.runs(0, times: 1), .runs(1, times: 1), .asks(1)]),
            ("two that ask", [.runs(0, times: 1), .asks(1), .asks(1)]),
        ]
        for (name, actors) in machines {
            let r = Self.check(actors)
            #expect(r.ok, "\(name): \(r.failure ?? "")")
            #expect(r.finals > 0, "\(name): no execution ended")
        }
    }
    @Test func eachRuleIsNeeded() {
        for flaw in [Flaw.clockLast, .endedLast, .addedFirst, .notTold] {
            #expect(!Self.check([.runs(0, times: 1), .asks(2)], flaw).ok, "\(flaw): nothing found")
        }
    }
}
}
