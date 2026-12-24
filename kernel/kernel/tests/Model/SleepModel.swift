// [BM] A thread that goes to sleep on a signal, and all that may end its sleep at once, on the model checker: a raise, its deadline and a kill, in
// every order. Checked: it is never left asleep, it is queued to run once, it is in no signal's queue when it runs, and a raised bit is either
// its or still there. (A domain is reaped only when its last thread has gone, so a killed thread left asleep would keep its domain for good.)
//
// Restated from the kernel, not run from it: Signals.wait, raise and cancel, Threads.kill and unblock, Deadlines.due and end, Scheduler.wake. A wait
// on an endpoint, a wait set or an address goes the same way. Every access outside the locks is a step, sequentially consistent.
import ModelCheck
import Testing

enum Sleep {
    enum Flaw { case none, sleeperDoesNotLook, killerLooksFirst, killerLeavesItQueued }
    enum Other { case raise, kill, deadline }
    static let lock = 0, bits = 1, queued = 2, state = 3, killed = 4, claim = 5, timer = 6, waits = 7, wakes = 8, got = 9, raised = 10, bell = 11, words = 12
    static let running: UInt64 = 1, blocked: UInt64 = 2, ready: UInt64 = 3
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    nonisolated(unsafe) static var flaw = Flaw.none

    static func read(_ at: Int, _ label: String) -> UInt64 { Checker.step(label); return get(at) }
    static func get(_ at: Int) -> UInt64 { Checker.observe(mem[at]); return mem[at] }
    static func write(_ at: Int, _ v: UInt64, _ label: String) { Checker.step(label); mem[at] = v }

    static func take() {
        while true {
            Checker.step("lock?")
            if get(lock) == 0 { mem[lock] = 1; return }
            Checker.kernelWaitAbove(0, Int64(get(bell)))
        }
    }
    static func give() { Checker.step("unlock"); mem[lock] = 0; mem[bell] += 1; Checker.kernelAdd(0) }
    /// Out of the signal's queue, its lock held: whether it was in it.
    static func takeOut() -> Bool { let was = get(queued) == 1; mem[queued] = 0; return was }

    static func wake() {
        guard read(state, "asleep?") == blocked else { return }
        Checker.step("claim")
        guard get(claim) == 0 else { return }
        mem[claim] = 1
        write(timer, 0, "off the timer")
        Checker.step("queue it to run")
        Checker.expect(get(queued) == 0, "it runs while the signal still has it")
        mem[state] = ready; mem[wakes] += 1
    }

    static func act(_ who: Other) {
        switch who {
        case .raise: raiser()
        case .kill: killer()
        case .deadline: deadline()
        }
    }

    static func sleeper() {
        take()
        if get(bits) != 0 { mem[bits] = 0; mem[got] = 1; give(); return }
        mem[timer] = 1; mem[waits] = 1; mem[queued] = 1
        write(claim, 0, "the claim is free")
        write(state, blocked, "blocked")
        let ends = flaw != .sleeperDoesNotLook && read(killed, "killed?") != 0 && takeOut()
        give()
        if ends { wake() }
    }
    static func raiser() {
        take()
        mem[bits] = 1; mem[raised] = 1
        let its = takeOut()
        if its { mem[bits] = 0; mem[got] = 1 }
        give()
        if its { wake() }
    }
    static func killer() {
        if flaw == .killerLooksFirst {
            let was = read(state, "state?")
            write(killed, 1, "mark")
            if was == blocked { unblock() }
            return
        }
        write(killed, 1, "mark")
        if read(state, "state?") == blocked { unblock() }                       // running: kicked, and it ends at its next entry
    }
    static func unblock() {
        if flaw == .killerLeavesItQueued { wake(); return }
        guard read(waits, "on what?") == 1 else { return }                      // its deadline has it in hand
        take()
        let its = takeOut()
        give()
        if its { wake() }
    }
    static func deadline() {
        Checker.step("due?")                                                    // under the queue's lock: the entry and what it stands for go together
        guard get(timer) == 1 else { return }
        mem[timer] = 0; mem[waits] = 0
        take()
        let its = takeOut()
        give()
        if its { wake() }
    }
}

extension Models {
@Suite struct SleepModel {
    static func check(_ others: [Sleep.Other], _ flaw: Sleep.Flaw = .none) -> Checker.Result {
        Sleep.flaw = flaw
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: Sleep.words * 8, alignment: 8)
        defer { region.deallocate() }
        Sleep.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let model = Checker.Model(
            name: "a sleep and its end", regions: [region], counters: 1,
            reset: {
                for i in 0..<Sleep.words { Sleep.mem[i] = 0 }
                Sleep.mem[Sleep.state] = Sleep.running; Sleep.mem[Sleep.claim] = 1
            },
            threads: [{ Sleep.sleeper() }] + others.map { who in { Sleep.act(who) } },
            final: { done, _ in
                let m = Sleep.mem!
                if !done.allSatisfy({ $0 }) { return "a core never got through" }
                if m[Sleep.raised] == 1, m[Sleep.bits] + m[Sleep.got] != 1 { return "a raise is lost" }
                // It may sleep on after a deadline that came before it slept, or where nobody ended its wait: only then.
                if m[Sleep.state] == Sleep.blocked, m[Sleep.killed] == 1 || m[Sleep.raised] == 1 || m[Sleep.timer] == 0 { return "left asleep" }
                if m[Sleep.state] == Sleep.ready, m[Sleep.wakes] != 1 { return "queued \(m[Sleep.wakes]) times" }
                return nil
            })
        return Checker.check(model)
    }

    @Test func aSleepEndsOnceWhoeverEndsIt() {
        let machines: [(String, [Sleep.Other])] = [("a raise and a kill", [.raise, .kill]), ("a deadline and a kill", [.deadline, .kill]),
                                                   ("a raise and a deadline", [.raise, .deadline])]
        for (name, others) in machines {
            let result = Self.check(others)
            #expect(result.ok, "\(name): \(result.failure ?? "")")
            #expect(result.finals > 0, "\(name): no execution ended")
        }
    }

    @Test func eachRuleIsNeeded() {
        let broken: [(Sleep.Flaw, String)] = [(.sleeperDoesNotLook, "left asleep"), (.killerLooksFirst, "left asleep"), (.killerLeavesItQueued, "still has it")]
        for (flaw, why) in broken {
            let failure = Self.check([.kill], flaw).failure
            #expect(failure?.contains(why) == true, "\(flaw): \(failure ?? "nothing found")")
        }
    }
}
}
