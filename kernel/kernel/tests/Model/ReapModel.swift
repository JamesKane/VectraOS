// [BM] The end of a domain (core/DomainEnd.swift, the file the kernel compiles) on the model checker: cores that kill it, make a thread in it, run
// one and close the last handle to it, in every order. Checked: it is reaped once, not while a killer is at it nor while a core is on its address
// space or runs its thread; every thread of it ends, a thread made meanwhile too; it is dead at the end, with the exit code of the one kill that
// counted; and its slot goes, whether its last handle closed before its end or after.
//
// Restated here from the kernel, not run from it: a thread's own states (ThreadKill.swift, Scheduler.pickNext and leave, Syscall.admit), the reap's
// steps (Domain.reap) and the last handle's (Arena.releaseLiving, endUnheld). Every access is a step, sequentially consistent, as the kernel's are.
@testable import AthanorCore
import ModelCheck
import Testing

/// One domain, up to two threads of it, up to three cores.
enum Ending {
    enum Flaw { case none, killerNotCounted, claimInTwoSteps, makerLooksOnce, shownBeforeCounted, leavesLate, closerLooksFirst, lastLooksOnce, countedBeforeTheMark }
    enum Core { case kill(UInt64), run(Int, exits: Bool), make(Int), makeOneThatStays(Int), closeHandle }

    static let state = 0, live = 1, code = 2, reaps = 3, handles = 4, slotGone = 5
    static let threadState = 6, killed = 8, claimed = 10, shown = 12, onRoot = 14, early = 17, words = 18
    static let created: UInt64 = 1, ready: UInt64 = 2, running: UInt64 = 3, exited: UInt64 = 4
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    nonisolated(unsafe) static var flaw = Flaw.none
    nonisolated(unsafe) static var threads = 1
    /// Whether a core closes the last handle; without one there is none from the start.
    nonisolated(unsafe) static var closes = false

    static func read(_ at: Int, _ label: String) -> UInt64 { Checker.step(label); return get(at) }
    static func get(_ at: Int) -> UInt64 { Checker.observe(mem[at]); return mem[at] }
    static func write(_ at: Int, _ v: UInt64, _ label: String) { Checker.step(label); mem[at] = v }
    static func swap(_ at: Int, _ v: UInt64, _ label: String) -> UInt64 { Checker.step(label); let old = get(at); mem[at] = v; return old }
}

/// The two words; a killer that isn't counted (a flaw) goes through `Uncounted`.
enum Counted: DomainEndWorld {
    static func count(_ d: UInt64, _ delta: UInt64) -> UInt64 {
        Checker.step(delta == 1 ? "count in" : "count out")
        let old = Ending.get(Ending.live)
        Ending.mem[Ending.live] = old &+ delta
        return old
    }
    static func threads(_ d: UInt64) -> UInt64 {
        if Ending.flaw == .countedBeforeTheMark, Ending.get(Ending.early) != 0 { let n = Ending.get(Ending.early); Ending.mem[Ending.early] = 0; return n }
        return Ending.flaw == .lastLooksOnce ? 0 : Ending.read(Ending.live, "how many counted in?")
    }
    static func state(_ d: UInt64) -> UInt64 { Ending.read(Ending.state, "state?") }
    static func exchangeState(_ d: UInt64, _ v: UInt64) -> UInt64 {
        if Ending.flaw == .countedBeforeTheMark { Ending.mem[Ending.early] = Ending.read(Ending.live, "threads, too early") }
        return Ending.swap(Ending.state, v, "state = \(v)")
    }
    static func raiseState(_ d: UInt64, _ v: UInt64) -> UInt64 {
        Checker.step("claim")
        let old = Ending.get(Ending.state)
        if Ending.flaw == .claimInTwoSteps { Checker.step("claim, its store") }
        Ending.mem[Ending.state] = max(old, v)
        return old
    }
}
enum Uncounted: DomainEndWorld {
    static func count(_ d: UInt64, _ delta: UInt64) -> UInt64 { Ending.read(Ending.live, "threads?") + (delta == 1 ? 0 : 1) }
    static func threads(_ d: UInt64) -> UInt64 { Counted.threads(d) }
    static func state(_ d: UInt64) -> UInt64 { Counted.state(d) }
    static func exchangeState(_ d: UInt64, _ v: UInt64) -> UInt64 { Counted.exchangeState(d, v) }
    static func raiseState(_ d: UInt64, _ v: UInt64) -> UInt64 { Counted.raiseState(d, v) }
}

struct EndingCore {
    typealias E = Ending
    let core: Int

    // Domain.reap: this core leaves for the boot address space, the domain's goes, and then the domain is dead and its slot with it.
    func reap() {
        guard DomainEnd<Counted>.claim(0) else { return }
        E.write(E.onRoot + core, 0, "to the boot address space")
        Checker.step("the root goes")
        for c in 0..<3 { Checker.expect(E.get(E.onRoot + c) == 0, "core \(c) is on the address space that goes") }
        for t in 0..<2 { Checker.expect(E.get(E.threadState + t) != E.running, "thread \(t) runs as its domain is reaped") }
        E.mem[E.reaps] += 1
        E.write(E.state, 3, "dead")
        if !E.closes || E.read(E.handles, "handles?") == 0 { E.mem[E.slotGone] = 1 }
    }
    func ended() { if DomainEnd<Counted>.threadEnded(0) { reap() } }

    // Threads.kill
    func kill(thread t: Int) {
        E.write(E.killed + t, 1, "mark thread \(t)")
        switch E.read(E.threadState + t, "thread \(t)?") {
        case E.created: if E.swap(E.claimed + t, 1, "claim thread \(t)") == 0 { E.write(E.threadState + t, E.exited, "thread \(t) exited"); ended() }
        case E.running: Checker.kernelAdd(t)                                        // the kick
        default: break
        }
    }

    func kill(code: UInt64) {
        let scan = { (threads: Bool) in
            E.write(E.code, code, "exit code")
            if threads { for t in 0..<E.threads {
                Checker.step("scan \(t)")
                Checker.expect(E.get(E.reaps) == 0, "the domain is reaped under its killer")
                if E.get(E.shown + t) != 0 { kill(thread: t) }
            } }
            Checker.expect(E.get(E.reaps) == 0, "the domain is reaped under its killer")
        }
        let mine = E.flaw == .killerNotCounted ? DomainEnd<Uncounted>.mark(0, first: scan) : DomainEnd<Counted>.mark(0, first: scan)
        if mine { reap() }
    }

    // Scheduler.pickNext, the program, and its end (Kernel.enter's, Scheduler.leave).
    func run(_ t: Int, exits: Bool) {
        E.write(E.threadState + t, E.running, "thread \(t) running")
        if E.read(E.killed + t, "killed?") == 0 {
            E.write(E.onRoot + core, 1, "to its address space")
            Checker.expect(E.get(E.reaps) == 0, "a thread runs in a reaped domain")
            if !exits { Checker.kernelWaitAbove(t, 0) }                              // it computes until it is kicked
            if E.flaw != .leavesLate { E.write(E.onRoot + core, 0, "leave") }
        }
        E.write(E.threadState + t, E.exited, "thread \(t) exited")
        ended()
        if E.flaw == .leavesLate { E.write(E.onRoot + core, 0, "leave, late") }
    }

    // Syscall.threadCreate and admit, then its start and run here.
    func make(_ t: Int, exits: Bool = true) {
        guard E.read(E.state, "live?") == 0 else { E.mem[E.threadState + t] = E.exited; return }
        E.mem[E.threadState + t] = E.created
        if E.flaw == .shownBeforeCounted { E.write(E.shown + t, 1, "show"); DomainEnd<Counted>.threadAdded(0) }
        else { DomainEnd<Counted>.threadAdded(0); E.write(E.shown + t, 1, "show") }
        if E.flaw != .makerLooksOnce, E.read(E.state, "still live?") != 0 { kill(thread: t); return }
        guard E.read(E.threadState + t, "start?") == E.created, E.swap(E.claimed + t, 1, "claim") == 0 else { return }
        run(t, exits: exits)
    }

    // Arena.releaseLiving
    func closeHandle() {
        if E.flaw == .closerLooksFirst {
            let over = E.read(E.state, "over?") >= 2
            if E.swap(E.handles, 0, "close") == 1, over { E.mem[E.slotGone] = 1 }
        } else if E.swap(E.handles, 0, "close") == 1, E.read(E.state, "over?") >= 2 { E.mem[E.slotGone] = 1 }
    }

    func act(_ what: E.Core) {
        switch what {
        case .kill(let code): kill(code: code)
        case .run(let t, let exits): run(t, exits: exits)
        case .make(let t): make(t)
        case .makeOneThatStays(let t): make(t, exits: false)
        case .closeHandle: closeHandle()
        }
    }
}

extension Models {
@Suite struct ReapModel {
    typealias E = Ending

    static func check(_ cores: [E.Core], _ flaw: E.Flaw = .none) -> Checker.Result {
        E.flaw = flaw
        E.threads = cores.contains { if case .make(1) = $0 { true } else { false } } ? 2 : 1
        E.closes = cores.contains { if case .closeHandle = $0 { true } else { false } }
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: E.words * 8, alignment: 8)
        defer { region.deallocate() }
        E.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let threads: [() -> Void] = cores.enumerated().map { i, what in { EndingCore(core: i).act(what) } }
        let model = Checker.Model(
            name: "a domain's end", regions: [region], counters: 2,
            reset: {
                for i in 0..<E.words { E.mem[i] = 0 }
                for what in cores {
                    if case .run(let t, _) = what { E.mem[E.threadState + t] = E.ready; E.mem[E.claimed + t] = 1; E.mem[E.shown + t] = 1; E.mem[E.live] += 1 }
                    if case .closeHandle = what { E.mem[E.handles] = 1 }
                }
            },
            threads: threads,
            final: { done, _ in
                if !done.allSatisfy({ $0 }) { return "a core never got through" }
                if E.mem[E.state] != 3 { return "left at state \(E.mem[E.state])" }
                if E.mem[E.reaps] != 1 { return "reaped \(E.mem[E.reaps]) times" }
                if E.mem[E.live] != 0 { return "\(Int64(bitPattern: E.mem[E.live])) threads counted at the end" }
                for t in 0..<2 where ![0, E.exited].contains(E.mem[E.threadState + t]) { return "thread \(t) left in state \(E.mem[E.threadState + t])" }
                if E.mem[E.code] == 0 { return "no exit code" }
                return E.mem[E.slotGone] == 1 ? nil : "its slot stays for good"
            })
        return Checker.check(model)
    }

    static let machines: [(String, [E.Core])] = [
        ("two kills and an exit", [.kill(7), .kill(8), .run(0, exits: true)]),
        ("a kill of a thread that computes", [.kill(7), .run(0, exits: false)]),
        ("a kill beside a new thread", [.kill(7), .make(0)]),
        ("a kill, a thread and a new one", [.kill(7), .run(0, exits: false), .make(1)]),
        ("two kills beside a new thread", [.kill(7), .kill(8), .make(0)]),
        ("a kill beside a new thread that computes", [.kill(7), .makeOneThatStays(0)]),
        ("the last handle closes at the end", [.kill(7), .run(0, exits: true), .closeHandle]),
    ]

    @Test func aDomainIsReapedOnceAndByNobodyTooEarly() {
        for (name, cores) in Self.machines {
            let result = Self.check(cores)
            #expect(result.ok, "\(name): \(result.failure ?? "")")
            #expect(result.finals > 0, "\(name): no execution ended")
        }
    }

    /// Each rule, broken: the checker finds what it is for.
    @Test func eachRuleIsNeeded() {
        let broken: [(E.Flaw, Int, String)] = [(.killerNotCounted, 0, "under its killer"), (.claimInTwoSteps, 4, "left at state 2"), (.makerLooksOnce, 2, "in a reaped domain"),
                                               (.shownBeforeCounted, 3, "under its killer"), (.leavesLate, 0, "on the address space"), (.closerLooksFirst, 6, "its slot stays"), (.lastLooksOnce, 0, "under its killer"),
                                               (.countedBeforeTheMark, 5, "never got through")]
        for (flaw, at, why) in broken {
            let failure = Self.check(Self.machines[at].1, flaw).failure
            #expect(failure?.contains(why) == true, "\(flaw): \(failure ?? "nothing found")")
        }
    }
}
}
