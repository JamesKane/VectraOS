// [BM] An object that counts its handles (Memory and Signal, in a table marked for it) ends at the last one closed (design 01 section 5), and
// nothing else ends it: a copy keeps it, a stale count never frees it twice, and a table that is not marked leaves objects to their domain.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct HandleCountTests {
        static func s(_ w: IpcTests.World, _ n: Call, _ a: UInt64...) -> UInt64 {
            Crucible.hostCore = 0
            KernelTests.call(w.fs, n, a.count > 0 ? a[0] : 0, a.count > 1 ? a[1] : 0, a.count > 2 ? a[2] : 0, a.count > 3 ? a[3] : 0, 0, 0)
            _ = Kernel.enter(core: 0, cause: .call, frame: w.fs)
            return Crucible.readWord(w.fs)
        }
        static func r1(_ w: IpcTests.World) -> UInt64 { Crucible.readWord(w.fs + 8) }
        static func live(_ kind: Kind) -> Int {
            let base = Kernel.arena(kind)
            var n = 0, i: UInt64 = 0
            while i < Arena.capacity(base) { if !Arena.isFree(base, i) { n += 1 }; i += 1 }
            return n
        }

        @Test func theLastHandleClosedEndsASignal() throws {
            let w = IpcTests.world()
            CapTable.setCounting(Domain.capTable(w.dom), true)
            let before = Self.live(.signal)
            #expect(Self.s(w, .signalCreate) == 0); let a = Self.r1(w)
            #expect(Self.live(.signal) == before + 1)
            #expect(Self.s(w, .capInfo, a) == 0); let rights = Crucible.readWord(w.fs + 16)
            #expect(Self.s(w, .capCopy, a, rights) == 0); let b = Self.r1(w)
            #expect(Self.s(w, .capClose, a) == 0)
            #expect(Self.live(.signal) == before + 1)                  // the copy keeps it
            #expect(Self.s(w, .capClose, b) == 0)
            #expect(Self.live(.signal) == before)                      // the last one ends it
            #expect(Self.s(w, .signalRaise, b, 1) != 0)                // and the handle is dead
        }

        @Test func aMemoryEndsTheSameWayAndAnUnmarkedTableLeavesItToTheDomain() throws {
            let w = IpcTests.world()
            let before = Self.live(.memory)
            #expect(Self.s(w, .memCreate, 1, 0) == 0); let plain = Self.r1(w)
            #expect(Self.s(w, .capClose, plain) == 0)
            #expect(Self.live(.memory) == before + 1)                  // not counted: it lives until its domain ends
            CapTable.setCounting(Domain.capTable(w.dom), true)
            #expect(Self.s(w, .memCreate, 1, 0) == 0); let counted = Self.r1(w)
            #expect(Self.live(.memory) == before + 2)
            #expect(Self.s(w, .capClose, counted) == 0)
            #expect(Self.live(.memory) == before + 1)
        }
    }
}
