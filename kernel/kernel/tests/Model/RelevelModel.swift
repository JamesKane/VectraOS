// [BM] A thread's new priority while the thread is queued on another core than it last ran on, and while a third core steals it, on the model checker, in
// every order. Checked: it is taken off a queue only by who finds it in that queue, and it ends in one queue, at its new level.
//
// Restated from the kernel, not run from it: Scheduler.enqueue, link, settle (after the new priority is stored: `relevel`), take and the steal's end in
// pickNext. A queue is what matters of it here: whether the thread is in it, and at which level. Every access is a step, sequentially consistent.
import ModelCheck
import Testing

enum Relevel {
    enum Flaw { case none, readyBeforeWhere, whereNotLookedAtAgain, levelReadBeforeReady }
    static let locks = 0, state = 2, last = 3, level = 4, queues = 5, bell = 7, words = 8           // locks and queues: one for each of two cores
    static let blocked: UInt64 = 2, ready: UInt64 = 3, inTransit: UInt64 = 9, old: UInt64 = 5, new: UInt64 = 7
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    nonisolated(unsafe) static var flaw = Flaw.none

    static func get(_ at: Int) -> UInt64 { Checker.observe(mem[at]); return mem[at] }
    static func read(_ at: Int, _ label: String) -> UInt64 { Checker.step(label); return get(at) }
    static func write(_ at: Int, _ v: UInt64, _ label: String) { Checker.step(label); mem[at] = v }

    static func take(_ core: Int) {
        while true {
            Checker.step("lock?")
            if get(locks + core) == 0 { mem[locks + core] = 1; return }
            Checker.kernelWaitAbove(0, Int64(get(bell)))
        }
    }
    static func give(_ core: Int) { Checker.step("unlock"); mem[locks + core] = 0; mem[bell] += 1; Checker.kernelAdd(0) }

    /// Into `core`'s queue, its lock held, at the level the thread has now.
    static func link(_ core: Int, _ l: UInt64) {
        Checker.expect(mem[queues] == 0 && mem[queues + 1] == 0, "queued twice")
        mem[queues + core] = l
    }

    /// A wake that places the thread on core 1; it last ran on core 0.
    static func enqueue() {
        take(1)
        let early = flaw == .levelReadBeforeReady ? read(level, "its level") : 0
        if flaw == .readyBeforeWhere { write(state, ready, "ready"); write(last, 1, "on core 1") }
        else { write(last, 1, "on core 1"); write(state, ready, "ready") }
        link(1, early != 0 ? early : read(level, "its level"))
        give(1)
    }

    static func relevel() {
        write(level, new, "the new level")
        while true {
            Checker.step("where?")
            let c = get(last), rung = get(bell)
            if c == inTransit { Checker.kernelWaitAbove(0, Int64(rung)); continue }
            let core = Int(c)
            take(core)
            let s = read(state, "state?")
            if flaw != .whereNotLookedAtAgain, read(last, "still there?") != c { give(core); continue }
            if s == ready {
                Checker.step("queued at the new level?")
                Checker.expect(get(queues + core) != 0, "taken off a queue it is not in")
                mem[queues + core] = 0
                link(core, get(level))
            }
            give(core)
            return
        }
    }

    /// Core 0 has nothing to run and takes what core 1 has queued.
    static func steal() {
        take(1)
        let took = get(queues + 1) != 0
        if took { mem[queues + 1] = 0; write(last, inTransit, "in transit") }
        give(1)
        guard took else { return }
        take(0)
        link(0, read(level, "its level"))
        write(last, 0, "on core 0")
        give(0)
    }
}

extension Models {
@Suite struct RelevelModel {
    static func check(thief: Bool, _ flaw: Relevel.Flaw = .none) -> Checker.Result {
        Relevel.flaw = flaw
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: Relevel.words * 8, alignment: 8)
        defer { region.deallocate() }
        Relevel.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let model = Checker.Model(
            name: "a new priority", regions: [region], counters: 1,
            reset: {
                for i in 0..<Relevel.words { Relevel.mem[i] = 0 }
                Relevel.mem[Relevel.state] = Relevel.blocked; Relevel.mem[Relevel.level] = Relevel.old
            },
            threads: [{ Relevel.enqueue() }, { Relevel.relevel() }] + (thief ? [{ Relevel.steal() }] : []),
            final: { done, _ in
                let m = Relevel.mem!
                if !done.allSatisfy({ $0 }) { return "a core never got through" }
                let at = m[Relevel.queues] + m[Relevel.queues + 1]
                if at == 0 { return "in no queue" }
                if at != Relevel.new { return "left at level \(at)" }
                return m[Relevel.queues + Int(m[Relevel.last])] == 0 ? "not where it says" : nil
            })
        return Checker.check(model)
    }

    @Test(arguments: [false, true]) func aQueuedThreadGetsItsNewLevelWhereverItIs(thief: Bool) {
        let result = Self.check(thief: thief)
        #expect(result.ok, "\(result.failure ?? "")")
        #expect(result.finals > 0, "no execution ended")
    }

    @Test func eachRuleIsNeeded() {
        let broken: [(Relevel.Flaw, String)] = [(.readyBeforeWhere, "a queue it is not in"), (.whereNotLookedAtAgain, "a queue it is not in"), (.levelReadBeforeReady, "left at level")]
        for (flaw, why) in broken {
            let failure = Self.check(thief: false, flaw).failure
            #expect(failure?.contains(why) == true, "\(flaw): \(failure ?? "nothing found")")
        }
    }
}
}
