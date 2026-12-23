// [BM] Pins and the two-part destroy (lib/object/src/Pins.swift, the file the kernel compiles) on the model checker: a slot whose object is destroyed,
// by one core or by two that both mean to (a last handle's close and a reaper's sweep), and used again, while others pin the object they know.
// Checked: a pinned reader sees its own object, never freed memory nor the slot's next occupant; the object's part 2 runs once a death, after the
// last pin; the slot is freed, and no pin is left counted.
//
// The checker's memory is sequentially consistent here, so what the orders in Pins.swift are for isn't shown. The Athanor workspace's spike S2 runs its
// copy of the file over a checker with weak orders.
@testable import AthanorCore
import ModelCheck
import Testing

/// The world of the model: each access a step of the checker's.
enum Stepped: World {
    static let words = 9, bells = 8                                               // the slot's eight words, and the lock's doorbell count
    nonisolated(unsafe) static var slot: UnsafeMutableRawPointer! = nil
    nonisolated(unsafe) static var scrubs = 0

    static func seen(_ v: UInt64) -> UInt64 { Checker.observe(v); return v }
    static func load(_ a: UnsafeRawPointer, _ o: Order) -> UInt64 { Checker.step("load \(a - UnsafeRawPointer(slot))"); return seen(NativeWorld.load(a, .relaxed)) }
    static func store(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) { Checker.step("store \(a - slot) = \(v)"); NativeWorld.store(a, v, .relaxed) }
    static func fetchAdd(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64 { Checker.step("add \(a - slot)"); return seen(NativeWorld.fetchAdd(a, v, .relaxed)) }
    static func exchange(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64 { Checker.step("swap \(a - slot)"); return seen(NativeWorld.exchange(a, v, .acqRel)) }
    static func fetchMax(_ a: UnsafeMutableRawPointer, _ v: UInt64, _ o: Order) -> UInt64 { Checker.step("max \(a - slot)"); return seen(NativeWorld.fetchMax(a, v, .relaxed)) }
    static func lock(_ a: UnsafeMutableRawPointer) {
        while true {
            Checker.step("lock?")
            if seen(NativeWorld.load(a, .relaxed)) == 0 { NativeWorld.store(a, 1, .relaxed); return }
            Checker.kernelWaitAbove(2, Int64(seen(NativeWorld.load(slot + 64, .relaxed))))
        }
    }
    static func unlock(_ a: UnsafeMutableRawPointer) {
        Checker.step("unlock")
        NativeWorld.store(a, 0, .relaxed)
        NativeWorld.store(slot + 64, NativeWorld.load(slot + 64, .relaxed) + 1, .relaxed)
        Checker.kernelAdd(2)
    }
    static func signal(_ doorbell: Int) { Checker.kernelAdd(doorbell) }
    static func scrub(_ s: UnsafeMutableRawPointer) {
        Checker.step("part 2 of the object")
        Checker.expect(NativeWorld.load(s + SlotWord.data, .relaxed) != SlotWord.poison, "part 2 of a freed object")
        scrubs += 1
    }
}

private enum BrokenBefore: Flaws { static var checkBeforePin: Bool { true } }
private enum BrokenScrub: Flaws { static var scrubAtKill: Bool { true } }
private enum BrokenLeak: Flaws { static var leakAtLastUnpin: Bool { true } }
private enum BrokenFlag: Flaws { static var untaggedClaim: Bool { true } }
private enum BrokenEqual: Flaws { static var equalityClaim: Bool { true } }
private enum LastIsOne: Flaws { static var generationMax: UInt64 { 1 } }
private enum Wraps: Flaws { static var generationMax: UInt64 { 1 }; static var neverRetires: Bool { true } }

extension Models {
@Suite struct PinsModel {
    enum Actor {
        /// Destroys the object it knows, waits for the slot, and makes the next, so many times; stops after the destroy where `reuses` is 0.
        case owner(reuses: Int)
        /// Another that means to destroy the first object, by its generation.
        case sweep
        /// Pins the object of `ticket` a step at a time and reads it. `counting`: by `countPin`, whose pin is given back whatever it answered.
        case reader([UInt64], counting: Bool)
    }
    static let contents: [UInt64] = [111, 222, 333]

    static func act<F: Flaws>(_ what: Actor, _: F.Type) {
        typealias Slot = CountedSlot<Stepped, F>
        let s = Stepped.slot!
        switch what {
        case .owner(let reuses):
            if reuses == 0 { _ = Slot.kill(s, gen: 0) }
            for r in 0..<reuses {
                _ = Slot.kill(s, gen: UInt64(r))
                Checker.kernelWaitAbove(SlotWord.slotFree, Int64(r))
                let g = Slot.create(s, data: contents[r + 1])
                Checker.expect(g == UInt64(r + 1), "the new object has generation \(g)")
            }
        case .sweep: _ = Slot.kill(s, gen: 0)
        case .reader(let tickets, let counting):
            for t in tickets {
                let pinned = counting ? Slot.countPin(s, gen: t) == .pinned : Slot.tryPin(s, gen: t)
                if pinned {
                    let d = Stepped.load(s + SlotWord.data, .relaxed)
                    Checker.expect(d == contents[Int(t)], d == SlotWord.poison ? "a pinned object read as freed memory" : "a pin of generation \(t) reads \(d)")
                    Checker.expect(Stepped.scrubs <= Int(t), "part 2 ran while the object was pinned")
                }
                if pinned || counting { Slot.unpin(s) }
            }
        }
    }

    static func check<F: Flaws>(_ actors: [Actor], _ flaws: F.Type) -> Checker.Result {
        let mem = UnsafeMutableRawBufferPointer.allocate(byteCount: Stepped.words * 8, alignment: 64)
        defer { mem.deallocate() }
        Stepped.slot = mem.baseAddress!
        var reuses = 0
        for a in actors { if case .owner(let r) = a { reuses = r } }
        let last = reuses
        let model = Checker.Model(
            name: "pins", regions: [mem], counters: 3,
            reset: {
                for w in 0..<Stepped.words { NativeWorld.store(Stepped.slot + w * 8, 0, .relaxed) }
                NativeWorld.store(Stepped.slot + SlotWord.data, contents[0], .relaxed)          // generation 0, alive, no pins
                Stepped.scrubs = 0
            },
            threads: actors.map { what in { act(what, F.self) } },
            final: { done, _ in
                func word(_ at: Int) -> UInt64 { NativeWorld.load(Stepped.slot + at, .relaxed) }
                if !done.allSatisfy({ $0 }) { return "the slot is never freed" }
                let state = word(SlotWord.state), deaths = max(last, 1)
                if state & F.pinMask != 0 { return "a pin is left counted" }
                if Stepped.scrubs != deaths { return "part 2 ran \(Stepped.scrubs) times for \(deaths) deaths" }
                if last > 0 { return state & F.dead == 0 && word(SlotWord.data) == contents[last] && word(SlotWord.free) == 0 ? nil : "the slot's new object is not whole" }
                let retired = F.generationMax == 1
                return (word(SlotWord.free) == 1) != retired ? nil : retired ? "a slot at its last generation is used again" : "the slot is not freed"
            })
        return Checker.check(model)
    }

    @Test func aPinnedObjectIsItsOwnUntilTheLastPin() {
        let machines: [(String, [Actor])] = [
            ("a destroy and a pin", [.owner(reuses: 1), .reader([0, 1], counting: false)]),
            ("the kernel's counted pin", [.owner(reuses: 1), .reader([0, 1], counting: true)]),
            ("two that destroy", [.owner(reuses: 1), .sweep, .reader([0], counting: false)]),
            ("two readers", [.owner(reuses: 1), .reader([0], counting: false), .reader([0], counting: true)]),
            ("two deaths", [.owner(reuses: 2), .reader([0, 1], counting: false)]),
        ]
        for (name, actors) in machines {
            let result = Self.check(actors, SoundPins.self)
            #expect(result.ok, "\(name): \(result.failure ?? "")")
            #expect(result.finals > 0, "\(name): no execution ended")
        }
        #expect(Self.check([.owner(reuses: 0), .reader([0, 1], counting: false)], LastIsOne.self).ok)
    }

    @Test func eachRuleIsNeeded() {
        let one: [Actor] = [.owner(reuses: 1), .reader([0], counting: false)]
        func caught<F: Flaws>(_ f: F.Type, _ actors: [Actor]) { let r = Self.check(actors, f); #expect(!r.ok, "\(f): nothing found") }
        caught(BrokenBefore.self, one)
        caught(BrokenScrub.self, one)
        caught(BrokenLeak.self, one)
        caught(BrokenFlag.self, [.owner(reuses: 1), .reader([0], counting: false), .reader([0], counting: false)])
        caught(BrokenEqual.self, [.owner(reuses: 2), .reader([0], counting: false), .reader([1], counting: false)])
        caught(Wraps.self, [.owner(reuses: 0), .reader([0], counting: false)])
    }
}
}
