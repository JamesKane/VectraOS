// [BM] The sampler's start and stop from two cores at once: one recording at a time, and every Memory a start was given is let go once.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct SampleTests {
        /// The sample a start or stop asks for is taken at that call's own return, not by a call that returns on another core first.
        @Test func aPointIsTakenOnTheCoreThatAsked() {
            Crucible.hostCore = 2
            Sample.askForPoint()
            Crucible.hostCore = 0
            #expect(!Sample.pointAsked(0) && Sample.pointAsked(2) && !Sample.pointAsked(2))
        }

        @Test func startsAndStopsOnTwoCoresHoldOneMemoryAndLetGoOfEach() {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            sampleFlags = 0; sampleHolding = nil                                                    // the flags' page was another test's machine's
            defer { sampleFlags = 0 }
            let memory = Kernel.arena(.memory), cores = 4, pages: UInt64 = 5
            let made = (0..<2).map { _ in MemoryObject.create(memory, pages: pages, eager: true)! }
            let frames = made.map { m in
                var f = InlineArray<512, UInt64>(repeating: 0)
                for p in 0..<pages { f[Int(p)] = UInt64(MemoryObject.present(MemoryObject.header(Arena.data(memory, m.index)), p)) << 12 }
                return f
            }
            for m in made { #expect(Arena.retain(memory, m.index, generation: m.generation)) }      // the handle its maker has
            Cores.touchFreeFrames()
            let started = Cores.meet + 8; Crucible.writeWord(started, 0)
            Cores.two { k in
                for _ in 0..<400 {
                    guard Arena.retain(memory, made[k].index, generation: made[k].generation) else { continue }
                    if Sample.start(frames: frames[k], pages: pages, hz: 1000, cores: cores, holding: made[k]) { Cores.count(started) }
                    else { Arena.release(memory, made[k].index, generation: made[k].generation) }
                    Sample.stop()
                }
            }
            #expect(!Sample.on && Cores.read(started) > 0)
            for m in made { #expect(Arena.handles(memory, m.index) == 1) }
        }
    }
}
