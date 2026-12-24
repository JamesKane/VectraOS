// [BM] The kernel's copies into a domain's memory against an unmap on another core (design 07 section 5): the page a copy found is the domain's
// until the copy is done, never one freed and handed to somebody else in the middle. Two host threads stand for the cores.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct UserCopyTests {
        /// One core copies a page of ones into an address of the domain; the other maps a page there, unmaps it, which frees it, takes free
        /// frames as another program would, and finds them still zero.
        @Test func aCopyNeverWritesAFrameThatWasFreed() {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let d = LastReferenceTests.domain()
            let ones = FrameTable.alloc()!, memory = Kernel.arena(.memory)
            for i in 0..<512 as Range<UInt64> { Crucible.writeWord(ones + i * 8, ~0) }
            let rw = Access(bits: 3), va: UInt64 = 0x4000_0000
            Cores.touchFreeFrames()
            let bad = Cores.meet + 8, done = Cores.meet + 16, copied = Cores.meet + 24
            for w in [bad, done, copied] { Crucible.writeWord(w, 0) }
            Cores.two { k in
                if k == 0 {
                    while Cores.read(done) == 0 { if UserMemory.write(d.rec, va, words: 512, from: ones) { Cores.count(copied) } }
                    return
                }
                var turn = 0
                while turn < 200_000, turn < 2_000 || Cores.read(copied) < 200 {
                    turn += 1
                    let m = MemoryObject.create(memory, pages: 1, eager: true)!
                    let h = MemoryObject.header(Arena.data(memory, m.index))
                    _ = Domain.map(d.rec, header: h, objectPages: 1, offset: 0, pages: 1, hint: va, access: rw, ceiling: rw, eager: true)
                    MemoryObject.destroy(memory, m.index, generation: m.generation)                 // the mapping has the page alone
                    _ = Domain.unmap(d.rec, va: va, pages: 1)                                       // and gives it up
                    var mine: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)                       // the page, and the index's three frames
                    mine.0 = FrameTable.alloc()!; mine.1 = FrameTable.alloc()!; mine.2 = FrameTable.alloc()!; mine.3 = FrameTable.alloc()!
                    for f in [mine.0, mine.1, mine.2, mine.3] {
                        Crucible.zeroPage(f)
                        var i: UInt64 = 0
                        while i < 512 { if Crucible.readWord(f + i * 8) != 0 { Cores.count(bad); break }; i += 1 }
                    }
                    for f in [mine.0, mine.1, mine.2, mine.3] { FrameTable.free(f) }
                }
                Cores.count(done)
            }
            #expect(Cores.read(bad) == 0)
            #expect(Cores.read(copied) > 0)                                                         // the copies did meet the page
        }

        @Test func aReapedDomainsMemoryIsRefused() {
            _ = KernelTests.boot()
            Crucible.hostCore = 0
            let d = LastReferenceTests.domain(), f = FrameTable.alloc()!
            _ = Arena.pinPresent(Kernel.arena(.domain), Domain.selfIndex(d.rec) - 1)                 // a caller that still has the record
            Domain.kill(d.rec, code: 1)
            #expect(!UserMemory.read(d.rec, 0x4000_0000, words: 1, to: f) && !UserMemory.write(d.rec, 0x4000_0000, words: 1, from: f))
        }
    }
}
