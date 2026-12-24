// [BM] A thread a debugger stops, resumes, and someone kills, as a core picks it to run, on the model checker, in every order. Checked: a killed thread
// ends, once; one that no debugger holds any more runs; one that is held doesn't.
//
// Restated from the kernel, not run from it: Scheduler.pickNext's parking, Debug.call's STOP and RESUME, Threads.kill and unblock, Scheduler.wake. A stop's
// lock is a step with its body; what the core does after its state says `blocked` is steps of their own, as the kill reads that without a lock.
import ModelCheck
import Testing

enum Stopping {
    enum Flaw { case none, resumerTakesNoLock, parkerDoesNotLook, wakeWithoutClaim }
    enum Other { case kill, stopThenResume, resume, hold }
    static let stops = 0, state = 1, parked = 2, killed = 3, claim = 4, lock = 5, ends = 6, bell = 7, words = 9
    static let ready: UInt64 = 1, running: UInt64 = 2, blocked: UInt64 = 3, exited: UInt64 = 4
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    nonisolated(unsafe) static var flaw = Flaw.none

    static func read(_ at: Int, _ label: String) -> UInt64 { Checker.step(label); return get(at) }
    static func get(_ at: Int) -> UInt64 { Checker.observe(mem[at]); return mem[at] }
    static func write(_ at: Int, _ v: UInt64, _ label: String) { Checker.step(label); mem[at] = v }
    static func claimIt() -> Bool { Checker.step("claim"); let was = get(claim); mem[claim] = 1; return was == 0 }

    static func take() {
        while true {
            Checker.step("lock?")
            if get(lock) == 0 { mem[lock] = 1; return }
            Checker.kernelWaitAbove(0, Int64(get(bell)))
        }
    }
    static func give() { Checker.step("unlock"); mem[lock] = 0; ring(0) }
    /// A doorbell, its count kept in memory too, where it is read without a step.
    static func ring(_ which: Int) { mem[bell + which] += 1; Checker.kernelAdd(which) }

    static func wake() {
        guard read(state, "asleep?") == blocked, flaw == .wakeWithoutClaim || claimIt() else { return }
        write(parked, 0, "on nothing")
        Checker.step("queue it to run")
        Checker.expect(get(state) == blocked, "queued while in state \(mem[state])")
        mem[state] = ready
        ring(1)
    }

    /// A core that picks the thread whenever it is queued, and goes back for it after a kick (a running thread's next entry).
    static func core() {
        while true {
            Checker.step("queued?")
            let seen = Int64(get(bell + 1))
            switch get(state) {
            case ready: mem[state] = running; pick()
            case running where get(killed) != 0 || get(stops) != 0: pick()             // its next entry: the queue and back, in one
            default: break
            }
            Checker.kernelWaitAbove(1, seen)
        }
    }
    static func pick() {
        if read(killed, "killed?") != 0 { end(); return }
        guard read(stops, "stopped?") > 0 else { return }
        take()
        let held = get(stops) > 0
        var over = false
        if held {
            write(claim, 0, "the claim is free")
            mem[parked] = 1
            write(state, blocked, "parked")
            over = flaw != .parkerDoesNotLook && read(killed, "killed since?") != 0 && claimIt()
        }
        give()
        if over { end() }
    }
    static func end() {
        Checker.step("ends")
        mem[state] = exited; mem[ends] += 1
    }

    static func act(_ who: Other) {
        switch who {
        case .kill:
            write(killed, 1, "mark")
            let s = read(state, "state?")
            if s == running { ring(1) }                                  // the kick
            else if s == blocked, read(parked, "on what?") == 1 { wake() }
        case .stopThenResume: stop(); resume()
        case .resume: resume()
        case .hold: break                                                            // a debugger that never resumes it
        }
    }
    static func stop() {
        take(); mem[stops] += 1; give()
        if read(state, "running?") == running { ring(1) }
    }
    static func resume() {
        if flaw != .resumerTakesNoLock { take() }
        Checker.step("one stop less")
        mem[stops] -= 1
        let now = get(stops)
        let its = now == 0 && read(state, "parked?") == blocked && get(parked) == 1
        if flaw != .resumerTakesNoLock { give() }
        if its { wake() }
    }
}

extension Models {
@Suite struct StopModel {
    static func check(_ others: [Stopping.Other], _ flaw: Stopping.Flaw = .none) -> Checker.Result {
        Stopping.flaw = flaw
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: Stopping.words * 8, alignment: 8)
        defer { region.deallocate() }
        Stopping.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let model = Checker.Model(
            name: "a stop", regions: [region], counters: 2,
            reset: {
                for i in 0..<Stopping.words { Stopping.mem[i] = 0 }
                Stopping.mem[Stopping.state] = Stopping.ready; Stopping.mem[Stopping.claim] = 1
                for who in others where who == .resume || who == .hold { Stopping.mem[Stopping.stops] += 1 }        // stopped before it was picked
            },
            threads: [{ Stopping.core() }] + others.map { who in { Stopping.act(who) } },
            final: { done, _ in
                let m = Stopping.mem!
                if !done.dropFirst().allSatisfy({ $0 }) { return "a caller never got through" }
                if m[Stopping.ends] > 1 { return "it ended \(m[Stopping.ends]) times" }
                if m[Stopping.killed] == 1 { return m[Stopping.state] == Stopping.exited ? nil : "killed, and left in state \(m[Stopping.state])" }
                if m[Stopping.stops] > 0 { return m[Stopping.state] == Stopping.blocked ? nil : "held, and in state \(m[Stopping.state])" }
                return m[Stopping.state] == Stopping.running ? nil : "nobody holds it, and it is in state \(m[Stopping.state])"
            })
        return Checker.check(model)
    }

    @Test func aStoppedThreadGoesOnOrEndsOnce() {
        let machines: [(String, [Stopping.Other])] = [("a stop and its resume", [.stopThenResume]), ("a resume and a kill", [.resume, .kill]),
                                                      ("one of two debuggers resumes it", [.resume, .hold]),
                                                      ("held for good, and killed", [.hold, .kill]), ("a stop, its resume and a kill", [.stopThenResume, .kill])]
        for (name, others) in machines {
            let result = Self.check(others)
            #expect(result.ok, "\(name): \(result.failure ?? "")")
            #expect(result.finals > 0, "\(name): no execution ended")
        }
    }

    @Test func eachRuleIsNeeded() {
        let broken: [(Stopping.Flaw, [Stopping.Other], String)] = [(.resumerTakesNoLock, [.resume], "nobody holds it"), (.parkerDoesNotLook, [.hold, .kill], "killed, and left"),
                                                                   (.wakeWithoutClaim, [.resume, .kill], "")]
        for (flaw, others, why) in broken {
            let failure = Self.check(others, flaw).failure
            #expect(failure != nil && (why.isEmpty || failure!.contains(why)), "\(flaw): \(failure ?? "nothing found")")
        }
    }
}
}
