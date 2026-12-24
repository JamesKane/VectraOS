// [BM] An object's destroy on two cores at once: the close of its last handle in one domain, and the reap of the domain that made it (its
// sweep saw the slot in use) in another. Part 1 must happen once per death: a second one, on a slot part 2 had already freed, added `dead`
// to a word that had it, which carried into the generation, cleared `dead`, and ran part 2 again on the poisoned data word (a signal's
// close then locked address 0xdead: the arm64 panic with far 0xdead once userland ran on every core).
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct DestroyTests {
        /// A signal made by domain `owner` with one handle, closed on one core while the owner's reap sweeps its slot on the other: the
        /// object ends once (its generation moves on by one, the slot is free and dead, its record's frame is freed once).
        @Test func aLastCloseAndAReapSweepEndTheObjectOnce() throws {
            _ = KernelTests.boot()
            Cores.touchFreeFrames()
            let base = Kernel.arena(.signal), owner: UInt64 = 0x77
            var rounds = 0, bad = 0
            while rounds < 500 {
                let free0 = FrameTable.freeFrames
                let rec = try #require(Signals.create())
                let made = try #require(Arena.allocate(base, data: rec, owner: owner))
                #expect(Arena.retain(base, made.index, generation: made.generation))                // its one handle
                Cores.two { k in
                    if k == 0 { Arena.release(base, made.index, generation: made.generation) }    // the last handle closes: part 1 (and 2)
                    else { var line = Domain.Line(); Domain.destroyIfOwned(.signal, base, made.index, by: owner, &line) } // the owner's reap, on the other core
                }
                let st = Crucible.readWord(Arena.slot(base, made.index) + UInt64(SlotWord.state))
                if st != SoundPins.dead | (made.generation + 1) << (SoundPins.pinBits + 1) || !Arena.isFree(base, made.index)
                    || FrameTable.freeFrames != free0 { bad += 1; break }
                rounds += 1
            }
            #expect(bad == 0 && rounds == 500)
        }

        /// The same, in the one order that went wrong, on one thread: the sweep reads the generation alive, the close ends the object
        /// (part 2 runs: no pin), then the sweep's destroy finds it dead and does nothing.
        @Test func aDestroyOfADeadObjectDoesNothing() throws {
            _ = KernelTests.boot()
            let base = Kernel.arena(.signal)
            let free0 = FrameTable.freeFrames
            let rec = try #require(Signals.create())
            let made = try #require(Arena.allocate(base, data: rec, owner: 0x77))
            let seen = try #require(Arena.liveGeneration(base, made.index))
            #expect(Arena.destroy(base, made.index, generation: made.generation))
            #expect(Arena.isFree(base, made.index) && FrameTable.freeFrames == free0)
            #expect(!Arena.destroy(base, made.index, generation: seen))
            let st = Crucible.readWord(Arena.slot(base, made.index) + UInt64(SlotWord.state))
            #expect(st == SoundPins.dead | (made.generation + 1) << (SoundPins.pinBits + 1))          // one death: dead, the generation on by one
            #expect(Arena.isFree(base, made.index) && FrameTable.freeFrames == free0)
        }
    }
}
