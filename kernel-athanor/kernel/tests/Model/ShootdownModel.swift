// [BM] The TLB shootdown (core/Shootdown.swift, the file the kernel compiles) on the model checker: two or three cores that run programs, unmap pages
// and take locks, in every order. A core's TLB starts full, is emptied by its flushes, and may take in any entry that is there at any time after one, the
// processor looking ahead. Checked: once an unmap has returned no core still translates the page, so nobody reaches a page that has been given to
// someone else; and every core's program ends.
//
// As on the machine, the kernel runs with its interrupts masked: a core in a program or asleep takes the interrupt at its next step, one in the
// kernel serves only where the code says so. The checker's memory is sequentially consistent; what the machine needs beyond that is that a count goes
// up after the entry's store, which its atomic add gives.
@testable import AthanorCore
import ModelCheck
import Testing

enum Cpus {
    enum Flaw { case none, servesBeforeFlushing, servesWhatCameMeanwhile, waiterIsDeaf, lockWaiterIsDeaf, asksBeforeChanging }
    enum Op { case unmap(Int), lockedUnmap(Int) }

    static let cores = 3, pages = 2
    static let askedAt = 0, servedAt = 3, pendingAt = 6, entryAt = 9, tlbAt = 11, lockAt = 17, seenAt = 18, doneAt = 21, bellAt = 24, words = 27
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    nonisolated(unsafe) static var flaw = Flaw.none
    nonisolated(unsafe) static var running = 2

    static func get(_ at: Int) -> UInt64 { Checker.observe(mem[at]); return mem[at] }
    /// Something core `c` may be waiting for has changed. The count is kept in memory too, where it is read without a step: it is there before the
    /// doorbell's, so a core that has read it waits for nothing it has not seen.
    static func bell(_ c: Int) { mem[bellAt + c] += 1; Checker.kernelAdd(c) }
    static func bells(except me: Int) { if three { bell(1) } else { for c in 0..<running where c != me { bell(c) } } }

    // Each a step.
    static func asked(_ core: Int) -> UInt64 { if !(three && core == 1) { Checker.step("asked \(core)?") }; return get(askedAt + core) }
    static func served(_ core: Int) -> UInt64 { if !(three && core == 1) { Checker.step("served \(core)?") }; return get(servedAt + core) }
    /// With three cores all of them asking all has too many orders: cores 1 and 2 ask core 0 alone, each as if it were the machine's other core. And
    /// the count and the interrupt are one step. (Two cores have both in full.)
    static var three: Bool { running == 3 }
    static func ask(_ core: Int) { Checker.step("ask \(core)"); mem[askedAt + core] += 1; if three { send(core) } }
    static func interrupt(_ core: Int) { if !three { Checker.step("interrupt \(core)"); send(core) } }
    static func send(_ core: Int) { mem[pendingAt + core] = 1; bell(core) }
    static func setServed(_ core: Int, _ count: UInt64) {
        Checker.step("served \(core) = \(count)")
        mem[servedAt + core] = flaw == .servesWhatCameMeanwhile ? mem[askedAt + core] : count
        bells(except: core)
        if flaw == .servesBeforeFlushing { Checker.step("the flush, late"); empty(core) }
    }
    static func empty(_ core: Int) { for p in 0..<pages { mem[tlbAt + core * pages + p] = 0 } }

    /// The checker's threads are the cores: a world each, since `flush` and `pause` don't say whose.
    enum On0: CoreNumber { static let core = 0 }
    enum On1: CoreNumber { static let core = 1 }
    enum On2: CoreNumber { static let core = 2 }
}

protocol CoreNumber { static var core: Int { get } }

enum Cpu<N: CoreNumber>: ShootdownWorld {
    static func asked(_ core: Int) -> UInt64 {
        if Cpus.flaw == .waiterIsDeaf, core == N.core { return 0 }
        return Cpus.asked(core)
    }
    static func served(_ core: Int) -> UInt64 { Cpus.served(core) }
    static func ask(_ core: Int) { Cpus.ask(core) }
    static func interrupt(_ core: Int) { Cpus.interrupt(core) }
    static func setServed(_ core: Int, _ count: UInt64) { Cpus.setServed(core, count) }
    static func flush() {
        guard Cpus.flaw != .servesBeforeFlushing else { return }
        Checker.step("flush \(N.core)")
        Cpus.empty(N.core)
        Checker.step("look ahead \(N.core)")
        for p in 0..<Cpus.pages where Cpus.get(Cpus.entryAt + p) != 0 { Cpus.mem[Cpus.tlbAt + N.core * Cpus.pages + p] = 1 }
    }
    /// A model thread can't spin: it sleeps until something it may be waiting for has changed since its last look.
    static func pause() {
        let bell = min(N.core, 1)                                                // cores 1 and 2 share one: with three cores they wait for the same
        Checker.kernelWaitAbove(bell, Int64(bitPattern: Cpus.get(Cpus.seenAt + N.core)))
        Cpus.mem[Cpus.seenAt + N.core] = Cpus.get(Cpus.bellAt + bell)
    }

    // MARK: the core

    static func takeInterrupt() {
        guard Cpus.get(Cpus.pendingAt + N.core) != 0 else { return }
        Cpus.mem[Cpus.pendingAt + N.core] = 0
        // The handler: `serve`, which a deaf waiter's flaw leaves whole.
        let asked = Cpus.asked(N.core)
        if Cpus.served(N.core) < asked { flush(); setServed(N.core, asked) }
    }
    static func unmap(_ page: Int) {
        if Cpus.flaw == .asksBeforeChanging { Shootdown<Cpu>.everyOther(than: Cpus.three ? 1 : N.core, of: 2) }
        Checker.step("clear entry \(page)")
        Cpus.mem[Cpus.entryAt + page] = 0
        Cpus.mem[Cpus.tlbAt + N.core * Cpus.pages + page] = 0
        if Cpus.flaw != .asksBeforeChanging { Shootdown<Cpu>.everyOther(than: Cpus.three ? 1 : N.core, of: 2) }
        for c in 0..<Cpus.running { Checker.expect(Cpus.get(Cpus.tlbAt + c * Cpus.pages + page) == 0, "core \(c) still translates page \(page)") }
    }
    /// A spin lock's wait serves (`Crucible.relax`).
    static func lock() {
        while true {
            Checker.step("lock?")
            if Cpus.get(Cpus.lockAt) == 0 { Cpus.mem[Cpus.lockAt] = 1; return }
            if Cpus.flaw != .lockWaiterIsDeaf { Shootdown<Cpu>.serve(N.core) }
            pause()
        }
    }
    static func unlock() { Checker.step("unlock"); Cpus.mem[Cpus.lockAt] = 0; Cpus.bells(except: N.core) }

    static func run(_ program: [Cpus.Op]) {
        for op in program {
            switch op {
            case .unmap(let p): unmap(p)
            case .lockedUnmap(let p): lock(); unmap(p); unlock()
            }
        }
        Cpus.mem[Cpus.doneAt + N.core] = 1
        while true { takeInterrupt(); pause() }                                  // asleep, its interrupts on: for ever
    }
}

/// One model at a time: a checker runs over globals.
@Suite(.serialized) enum Models {}

extension Models {
@Suite struct ShootdownModel {
    typealias Op = Cpus.Op

    static func check(_ programs: [[Op]], _ flaw: Cpus.Flaw = .none) -> Checker.Result {
        Cpus.flaw = flaw
        Cpus.running = programs.count
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: Cpus.words * 8, alignment: 8)
        defer { region.deallocate() }
        Cpus.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        var threads: [() -> Void] = [{ Cpu<Cpus.On0>.run(programs[0]) }, { Cpu<Cpus.On1>.run(programs[1]) }]
        if programs.count > 2 { threads.append { Cpu<Cpus.On2>.run(programs[2]) } }
        let model = Checker.Model(
            name: "a shootdown", regions: [region], counters: programs.count,
            reset: {
                for i in 0..<Cpus.words { Cpus.mem[i] = 0 }
                for p in 0..<Cpus.pages { Cpus.mem[Cpus.entryAt + p] = 1 }
                for t in 0..<(Cpus.three ? 1 : 2) * Cpus.pages { Cpus.mem[Cpus.tlbAt + t] = 1 }
            },
            threads: threads,
            final: { _, _ in (0..<programs.count).allSatisfy { Cpus.mem[Cpus.doneAt + $0] == 1 } ? nil : "a core never got through" })
        return Checker.check(model)
    }

    static let programs: [(String, [[Op]])] = [
        ("one unmaps while the other's program runs", [[.unmap(0)], []]),
        ("both unmap at once", [[.unmap(0)], [.unmap(1)]]),
        ("one waits for the other's lock", [[.lockedUnmap(0)], [.lockedUnmap(1)]]),
        ("two ask a third", [[], [.unmap(0)], [.unmap(1)]]),
    ]

    @Test func noCoreTranslatesAPageGivenAway() {
        for (name, program) in Self.programs {
            let result = Self.check(program)
            #expect(result.ok, "\(name): \(result.failure ?? "")")
            #expect(result.finals > 0, "\(name): no execution ended")
        }
    }

    /// Each rule of Shootdown.swift, broken: the checker finds what it is for.
    @Test func eachRuleIsNeeded() {
        let broken: [(Cpus.Flaw, Int, String)] = [(.servesBeforeFlushing, 0, "translates"), (.asksBeforeChanging, 0, "translates"),
                                                  (.servesWhatCameMeanwhile, 3, "translates"), (.waiterIsDeaf, 1, "never got through"),
                                                  (.lockWaiterIsDeaf, 2, "never got through")]
        for (flaw, at, why) in broken {
            let failure = Self.check(Self.programs[at].1, flaw).failure ?? "nothing found"
            #expect(failure.contains(why), "\(flaw): \(failure)")
        }
    }
}
}
