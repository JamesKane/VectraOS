// [BM] A core that goes idle while another queues a thread behind a running one, on the model checker, in every order. Checked: the thread isn't left
// waiting while the idle core sleeps, and the count of idle cores is their marks added up.
//
// Restated from the kernel, not run from it: Scheduler.markIdle, markBusy, idleCores, kickAnIdleCore, and the look for work elsewhere in pickNext. Every
// access is a step, sequentially consistent: the kernel has a full barrier between each side's store and its look.
import ModelCheck
import Testing

enum Idle {
    enum Flaw { case none, looksBeforeItCounts, readsTheCountFirst }
    static let queued = 0, count = 1, mark = 2, kicked = 4, ran = 6, words = 8                       // mark, kicked: one for each of two cores
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    nonisolated(unsafe) static var flaw = Flaw.none

    static func get(_ at: Int) -> UInt64 { Checker.observe(mem[at]); return mem[at] }
    static func read(_ at: Int, _ label: String) -> UInt64 { Checker.step(label); return get(at) }
    static func add(_ at: Int, _ v: UInt64, _ label: String) { Checker.step(label); mem[at] &+= v }

    static func markIdle(_ core: Int) {
        Checker.step("mark")
        let was = get(mark + core); mem[mark + core] = 1
        if was == 0 { add(count, 1, "count in") }
    }
    static func markBusy(_ core: Int) {
        guard read(mark + core, "marked?") != 0 else { return }
        Checker.step("unmark"); mem[mark + core] = 0
        add(count, ~0, "count out")
    }
    /// A core with nothing in its own queue: it takes the queued thread, or sleeps until it is kicked, and then looks once more.
    static func idler(_ core: Int) {
        if flaw == .looksBeforeItCounts, take(core) { return }
        markIdle(core)
        if flaw != .looksBeforeItCounts, take(core) { return }
        Checker.step("sleep")
        if get(kicked + core) != 0 { _ = take(core) }
    }
    static func take(_ core: Int) -> Bool {
        Checker.step("anything queued?")
        guard get(queued) != 0 else { return false }
        mem[queued] = 0; mem[ran] += 1
        markBusy(core)
        return true
    }
    static func waker() {
        let early = flaw == .readsTheCountFirst ? read(count, "how many idle?") : 0
        add(queued, 1, "queue it")
        let idle = flaw == .readsTheCountFirst ? early : read(count, "how many idle?")
        guard idle != 0 else { return }
        for core in 0..<2 where read(mark + core, "is it idle?") != 0 { Checker.step("kick"); mem[kicked + core] = 1; return }
    }
}

extension Models {
@Suite struct IdleModel {
    static func check(idlers: Int, _ flaw: Idle.Flaw = .none) -> Checker.Result {
        Idle.flaw = flaw
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: Idle.words * 8, alignment: 8)
        defer { region.deallocate() }
        Idle.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let model = Checker.Model(
            name: "a core goes idle", regions: [region], counters: 1,
            reset: { for i in 0..<Idle.words { Idle.mem[i] = 0 } },
            threads: [{ Idle.waker() }] + (0..<idlers).map { core in { Idle.idler(core) } },
            final: { done, _ in
                let m = Idle.mem!
                if !done.allSatisfy({ $0 }) { return "a core never got through" }
                if m[Idle.count] != m[Idle.mark] + m[Idle.mark + 1] { return "the count is \(m[Idle.count])" }
                // A core kicked after its sleep began takes the thread then: only a thread nobody was kicked for is left.
                if m[Idle.queued] != 0, m[Idle.mark] + m[Idle.mark + 1] != 0, m[Idle.kicked] + m[Idle.kicked + 1] == 0 { return "left waiting beside a sleeping core" }
                return m[Idle.ran] > 1 ? "run twice" : nil
            })
        return Checker.check(model)
    }

    @Test(arguments: [1, 2]) func aQueuedThreadIsSeenByACoreThatGoesIdle(idlers: Int) {
        let result = Self.check(idlers: idlers)
        #expect(result.ok, "\(result.failure ?? "")")
        #expect(result.finals > 0, "no execution ended")
    }

    @Test func eachOrderIsNeeded() {
        for flaw in [Idle.Flaw.looksBeforeItCounts, .readsTheCountFirst] {
            let failure = Self.check(idlers: 1, flaw).failure
            #expect(failure?.contains("left waiting") == true, "\(flaw): \(failure ?? "nothing found")")
        }
    }
}
}
