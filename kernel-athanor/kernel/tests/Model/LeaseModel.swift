// [BM] The end of a lease (core/LeaseEnd.swift, the file the kernel compiles) on the model checker: cores that end a lease and one derived from it,
// while others map a window of it, or derive a new lease, in every order. Checked: once a lease is said to be clear nothing of it, nor of what was
// derived from it, is mapped, and nothing gets mapped after; every lease ends; its holder is told so once.
//
// Restated here from the kernel, not run from it: a mapping's making (Hardware.map and Domain.mapDevice), a derivation (Hardware.derive), the walk that
// takes mappings out (Domain.severDevice) and the budgets (Lines). Every access is a step, sequentially consistent; a lock's body is one.
@testable import AthanorCore
import ModelCheck
import Testing

enum Leases: LeaseEndWorld {
    enum Flaw { case none, stateIsAdded, secondEnderReturns, budgetGoesFirst, clearBeforeTheDerived, mapperLooksAfter, orphanTakenIsPassed }
    enum Core { case end(Int, gone: Bool), map(Int), derive }
    /// Lease 0, 1 derived from it, and 2, derived by a core of the model.
    static let count = 3
    static let stateAt = 0, windowAt = 3, mappedAt = 6, liveAt = 9, parentAt = 12, toldAt = 15, clearsAt = 18, bellAt = 21, words = 22
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<UInt64>! = nil
    nonisolated(unsafe) static var flaw = Flaw.none

    static func get(_ at: Int) -> UInt64 { Checker.observe(mem[at]); return mem[at] }
    static func read(_ at: Int, _ label: String) -> UInt64 { Checker.step(label); return get(at) }
    static func ring() { mem[bellAt] += 1; Checker.kernelAdd(0) }
    static func isUnder(_ l: Int, _ top: Int) -> Bool {
        var at = l
        while at != top { guard get(parentAt + at) != 0 else { return false }; at = Int(get(parentAt + at)) - 1 }
        return true
    }
    /// What clear promises of `lease`: the lease named, not one on the way to its end (LeaseEnd.swift).
    static func judge(_ lease: Int) {
        for l in 0..<count where isUnder(l, lease) {
            Checker.expect(get(mappedAt + l) == 0, "lease \(lease) is clear and lease \(l) is still mapped")
        }
    }

    // MARK: LeaseEndWorld
    static func state(_ arena: (Kind) -> UInt64, _ lease: UInt64) -> UInt64 {
        let s = read(stateAt + Int(lease), "state of \(lease)?")
        seen = Int64(get(bellAt))
        return flaw == .secondEnderReturns ? LeaseState.clear : s
    }
    static func raise(_ arena: (Kind) -> UInt64, _ lease: UInt64, to v: UInt64) -> UInt64 {
        Checker.step("state of \(lease) to \(v)")
        let was = get(stateAt + Int(lease))
        if flaw == .stateIsAdded { Checker.step("state of \(lease), its add"); mem[stateAt + Int(lease)] += v &- was } else { mem[stateAt + Int(lease)] = max(was, v) }
        Checker.expect(get(stateAt + Int(lease)) != LeaseState.clear || v == LeaseState.clear || was == LeaseState.clear, "lease \(lease) is clear by a sum")
        return was
    }
    static func takeApart(_ arena: (Kind) -> UInt64, _ lease: UInt64) {
        let l = Int(lease)
        if flaw == .budgetGoesFirst { finishBudget(l) }
        if flaw == .clearBeforeTheDerived { tell(lease, 2) }
        Checker.step("the windows of \(l) end"); mem[windowAt + l] = 0
        Checker.step("the mappings of \(l) go"); mem[mappedAt + l] = 0
    }
    static func finishBudget(_ l: Int) { Checker.step("budget of \(l) over"); mem[liveAt + l] = 0; ring() }
    static func endBudget(_ lease: UInt64) { if flaw != .budgetGoesFirst { finishBudget(Int(lease)) } }
    static func orphan(_ arena: (Kind) -> UInt64) -> LeaseOrphan {
        Checker.step("an orphan?")
        var taken = false
        for l in 0..<count where get(liveAt + l) == 1 && get(parentAt + l) != 0 {
            guard get(liveAt + Int(get(parentAt + l)) - 1) == 0 else { continue }
            if get(stateAt + l) >= LeaseState.severing { taken = true; continue }
            mem[stateAt + l] = LeaseState.severing
            return .claimed(UInt64(l))
        }
        seen = Int64(get(bellAt))
        return taken && flaw != .orphanTakenIsPassed ? .taken : .none
    }
    static func unpin(_ arena: (Kind) -> UInt64, _ lease: UInt64) {}
    static func tell(_ lease: UInt64, _ told: UInt64) {
        Checker.step("tell of \(lease): \(told)")
        if told == 1, get(toldAt + Int(lease)) == 2 { return }                    // the notice that it is clear ended the binding (LeaseNotices.moved)
        mem[toldAt + Int(lease)] = told
        if told == 2 { mem[clearsAt + Int(lease)] += 1; if lease == 0 { judge(0) } }
        ring()
    }
    /// A model thread can't spin: it waits for something to have changed since the look that found it must (`seen`: nothing runs between the two).
    nonisolated(unsafe) static var seen: Int64 = 0
    static func pause() { Checker.kernelWaitAbove(0, seen) }

    // MARK: the cores
    static func act(_ what: Core) {
        let none: (Kind) -> UInt64 = { _ in 0 }
        switch what {
        case .end(let l, let gone):
            if !gone, LeaseEnd<Leases>.quiesce(none, UInt64(l)) { return }
            LeaseEnd<Leases>.sever(none, UInt64(l))
            judge(l)                                                              // END and DONE return: what they promise
        case .map(let l):
            guard read(windowAt + l, "window of \(l)?") == 1 else { return }       // resolved, and pinned
            Checker.step("map \(l)")                                               // under the domain's lock
            if flaw != .mapperLooksAfter, get(stateAt + l) != LeaseState.held { return }
            Checker.expect(get(toldAt + l) != 2, "lease \(l) is mapped after it was said to be clear")
            mem[mappedAt + l] = 1
            if flaw == .mapperLooksAfter, read(stateAt + l, "ended meanwhile?") != LeaseState.held { Checker.step("unmap"); mem[mappedAt + l] = 0 }
        case .derive:
            guard read(stateAt, "held?") == LeaseState.held else { return }
            Checker.step("carve")                                                  // under the budgets' lock
            guard get(liveAt) == 1 else { return }
            mem[parentAt + 2] = 1; mem[liveAt + 2] = 1
            Checker.step("a window of 2"); mem[windowAt + 2] = 1
            // Not for safety, as its parent's end finds it by its budget: so that its maker is refused, and not handed a lease that has ended.
            if read(stateAt, "still held?") != LeaseState.held { LeaseEnd<Leases>.sever(none, 2); return }
        }
    }
}

extension Models {
@Suite struct LeaseModel {
    typealias L = Leases
    static func check(_ cores: [L.Core], _ flaw: L.Flaw = .none) -> Checker.Result {
        L.flaw = flaw
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: L.words * 8, alignment: 8)
        defer { region.deallocate() }
        L.mem = region.baseAddress!.assumingMemoryBound(to: UInt64.self)
        let model = Checker.Model(
            name: "a lease's end", regions: [region], counters: 1,
            reset: {
                for i in 0..<L.words { L.mem[i] = 0 }
                for l in 0..<2 { L.mem[L.windowAt + l] = 1; L.mem[L.liveAt + l] = 1; L.mem[L.mappedAt + l] = 1 }
                L.mem[L.parentAt + 1] = 1
            },
            threads: cores.map { what in { L.act(what) } },
            final: { done, _ in
                if !done.allSatisfy({ $0 }) { return "a core never got through" }
                var ended = false                                                  // lease 0's end was asked for good
                for c in cores { if case .end(0, gone: true) = c { ended = true } }
                guard ended else { return nil }
                for l in 0..<L.count where l < 2 || L.mem[L.parentAt + l] != 0 {
                    if L.mem[L.stateAt + l] != LeaseState.clear { return "lease \(l) left in state \(L.mem[L.stateAt + l])" }
                    if L.mem[L.mappedAt + l] != 0 { return "lease \(l) left mapped" }
                    if L.mem[L.clearsAt + l] != 1 { return "the end of lease \(l) told \(L.mem[L.clearsAt + l]) times" }
                }
                return nil
            })
        return Checker.check(model)
    }

    static let machines: [(String, [L.Core])] = [
        ("an end and a map", [.end(0, gone: true), .map(0)]),
        ("a parent's end and a map of its child", [.end(0, gone: true), .map(1)]),
        ("two ends", [.end(0, gone: true), .end(0, gone: true)]),
        ("a quiescing and an end", [.end(0, gone: false), .end(0, gone: true)]),
        ("a parent's end and its child's", [.end(0, gone: true), .end(1, gone: true)]),
        ("an end and a derivation", [.end(0, gone: true), .derive]),
        ("a parent's end, its child's and a map", [.end(0, gone: true), .end(1, gone: true), .map(1)]),
    ]

    @Test func whatIsClearIsGone() {
        for (name, cores) in Self.machines {
            let result = Self.check(cores)
            #expect(result.ok, "\(name): \(result.failure ?? "")")
            #expect(result.finals > 0, "\(name): no execution ended")
        }
    }

    @Test func eachRuleIsNeeded() {
        let broken: [(L.Flaw, Int)] = [(.stateIsAdded, 3), (.secondEnderReturns, 2), (.budgetGoesFirst, 4), (.clearBeforeTheDerived, 0),
                                       (.mapperLooksAfter, 0), (.orphanTakenIsPassed, 4)]
        for (flaw, at) in broken {
            let failure = Self.check(Self.machines[at].1, flaw).failure
            #expect(failure != nil, "\(flaw): nothing found")
        }
    }
}
}
