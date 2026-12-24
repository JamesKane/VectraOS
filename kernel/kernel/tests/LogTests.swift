// [BM] log_write on the host: the LOG authority gates it, a parent passes on only what it has, any byte alignment works.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct LogTests {
        static func put(_ w: IpcTests.World, _ at: UInt64, _ text: [UInt8]) {
            var word: UInt64 = 0, i = 0
            var base = at & ~7
            let f = FrameTable.alloc()!
            while i < text.count + Int(at & 7) {
                let k = i - Int(at & 7)
                if k >= 0 { word |= UInt64(text[k]) << UInt64((i & 7) * 8) }
                i += 1
                if i & 7 == 0 || i == text.count + Int(at & 7) { Crucible.writeWord(f, word); #expect(UserMemory.write(w.dom, base, words: 1, from: f)); word = 0; base += 8 }
            }
        }

        @Test func withoutTheAuthorityTheCallIsRefusedAndWithItTheBytesArrive() throws {
            let w = IpcTests.world()
            Self.put(w, w.base + 3, Array("hello, log".utf8))
            Crucible.consoleOutput = []
            #expect(IpcTests.server(w, .logWrite, w.base + 3, 10) == .resume && Crucible.readWord(w.fs) == UInt64(Status.noRights.rawValue))
            Domain.setAuthority(w.dom, Domain.authorityLog)
            #expect(IpcTests.server(w, .logWrite, w.base + 3, 10) == .resume && Crucible.readWord(w.fs) == 0)
            #expect(Crucible.consoleOutput == Array("hello, log".utf8))
            #expect(IpcTests.server(w, .logWrite, w.base + 3, 300) == .resume && Crucible.readWord(w.fs) == UInt64(Status.invalid.rawValue))
            #expect(IpcTests.server(w, .logWrite, 0x10, 4) == .resume && Crucible.readWord(w.fs) == UInt64(Status.invalid.rawValue))
        }

        @Test func aChildGetsOnlyTheAuthorityItsParentHas() throws {
            let w = IpcTests.world()
            #expect(KillTests.s(w, .domainCreate, 1) == 0)                                          // the parent has none: nothing passes
            var rec = Self.recordOf(w, KillTests.r1(w)); #expect(Domain.authority(rec) == 0)
            Domain.setAuthority(w.dom, Domain.authorityLog)
            #expect(KillTests.s(w, .domainCreate, 1) == 0)
            rec = Self.recordOf(w, KillTests.r1(w)); #expect(Domain.authority(rec) == 1)
            #expect(KillTests.s(w, .domainCreate, 0) == 0)
            rec = Self.recordOf(w, KillTests.r1(w)); #expect(Domain.authority(rec) == 0)
        }

        static func recordOf(_ w: IpcTests.World, _ h: UInt64) -> UInt64 {
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: h), kind: .domain, need: Rights(bits: 0)) else { return 0 }
            return Arena.data(Kernel.arena(.domain), e.index)
        }
    }
}
