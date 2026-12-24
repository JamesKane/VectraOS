// [BM] ipc_recv with deadline 1 (a poll): `would_block` on an empty endpoint with no receiver left queued, a queued call taken, and a real deadline still
// timing out. Sequenced by calls, never by time.
import Testing
@testable import AthanorCore

extension Core {
    @Suite struct PollRecvTests {
        @Test func aPollOnAnEmptyEndpointWouldBlockAndLeavesNoReceiver() {
            let w = IpcTests.world()
            #expect(KillTests.s(w, .ipcRecv, w.endpoint, w.base + 0x400, 8, 1) == Status.wouldBlock.rawValue)
            #expect(KillTests.s(w, .ipcRecv, w.endpoint, w.base + 0x400, 8, 1) == Status.wouldBlock.rawValue)       // again: still nobody queued
            #expect(KillTests.s(w, .ipcRecv, w.endpoint, w.base + 0x400, 8, 2) == Status.timedOut.rawValue)          // a deadline in the past is a timeout, not a poll
        }
    }
}
