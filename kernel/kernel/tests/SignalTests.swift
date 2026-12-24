// [BM] Signal, bit mode, on the host: the boot-style world of IpcTests (a server thread on core 0, a client on core 1).
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct SignalTests {
        static func make(_ w: IpcTests.World) -> UInt64 {
            _ = IpcTests.server(w, .signalCreate)
            return Crucible.readWord(w.fs + 8)
        }

        @Test func raisedBitsAreTakenOnceAndWaitersSleepUntilARaise() throws {
            let w = IpcTests.world()
            let s = Self.make(w)
            #expect(Crucible.readWord(w.fs) == 0)
            #expect(IpcTests.client(w, .signalWait, s, 0x6, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.wouldBlock.rawValue))   // polling
            #expect(IpcTests.server(w, .signalRaise, s, 0x5) == .resume && Crucible.readWord(w.fs) == 0)
            #expect(IpcTests.client(w, .signalWait, s, 0x6, 0) == .resume && Crucible.readWord(w.fc + 8) == 0x4)          // bit 2 only
            #expect(IpcTests.client(w, .signalWait, s, 0x6, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.wouldBlock.rawValue))   // and it is gone
            // a sleeper
            #expect(IpcTests.client(w, .signalWait, s, 0x2, 0) == .idle && Thread.state(w.client) == .blocked)
            #expect(IpcTests.server(w, .signalRaise, s, 0x8) == .resume && Thread.state(w.client) == .blocked)           // not its bit
            Crucible.kicks = []
            #expect(IpcTests.server(w, .signalRaise, s, 0xa) == .resume && Thread.state(w.client) == .ready && Crucible.kicks == [1])
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == 0 && Crucible.readWord(w.fc + 8) == 0x2)
            // bit 3 stayed set (0x8 | 0xa = 0xa, minus the 0x2 taken)
            #expect(IpcTests.client(w, .signalWait, s, 0x8, 1) == .resume && Crucible.readWord(w.fc + 8) == 0x8)
        }

        @Test func aDestroyedSignalFailsItsWaiters() throws {
            let w = IpcTests.world()
            let s = Self.make(w)
            #expect(IpcTests.client(w, .signalWait, s, 1, 0) == .idle)
            guard case .entry(let e) = CapTable.find(Domain.capTable(w.dom), Handle(raw: s), kind: .signal, need: Rights(bits: 0)) else { Issue.record("no signal"); return }
            Arena.destroy(Kernel.arena(.signal), e.index, generation: e.objectGeneration)
            #expect(Thread.state(w.client) == .ready)
            Crucible.hostCore = 1
            #expect(Kernel.begin(core: 1, frame: w.fc) == .resume && Crucible.readWord(w.fc) == UInt64(Status.revoked.rawValue))
            #expect(IpcTests.client(w, .signalRaise, s, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.revoked.rawValue))
            #expect(IpcTests.client(w, .signalWait, 0x99, 1, 1) == .resume && Crucible.readWord(w.fc) == UInt64(Status.badHandle.rawValue))
        }
    }
}
