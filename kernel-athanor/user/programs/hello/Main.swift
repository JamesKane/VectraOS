// [BM] hello: a program started by userboot in a domain of its own. Its argument is its startup block. It logs, reads the block
// (which holds a handle to its own domain), and ends the domain with 7.
//
// Given an endpoint (user0), it first hands userboot what outlives it: a Memory holding a mark and a Signal, both made here, sent in a call
// whose reply is a Doorbell on userboot's own signal. It rings the doorbell once, waits on its Signal until userboot says it has closed its own
// copy of the doorbell, and ends: its domain's end closes the last doorbell handle, which tells userboot its peer has gone.

import Sys
nonisolated(unsafe) var buffer: (UInt64, UInt64, UInt64, UInt64) = (0xfeed, 0, 0, 0)

/// The doorbell call (38) and its RING operation; Sys does not name them yet.
let doorbellCall: UInt64 = 38, doorbellRing: UInt64 = 1
let mark: UInt64 = 0x1a57_4ef0_0000_0007

/// Makes the Memory and the Signal, sends them to `endpoint`, rings the doorbell the reply carries and waits for userboot's word. False on any failure.
func handOver(_ endpoint: UInt64) -> Bool {
    let m = sys(Call.memCreate, 1, 1)                                                       // one eager page
    guard m.status == 0 else { return false }
    let at = sys(Call.vmMap, Process.own, m.r1, 0, 4096, 0, Prot.read | Prot.write)
    guard at.status == 0 else { return false }
    store64(at.r1, mark)
    _ = sys(Call.vmUnmap, Process.own, at.r1, 4096)
    let s = sys(Call.signalCreate)
    guard s.status == 0 else { return false }
    buffer = (m.r1, s.r1, 0, 0)
    let r = sys(Call.ipcCall, endpoint, address(of: &buffer), 2 | 2 << 8, 0x24, 4)          // two words, both handles; a reply of up to four
    guard r.status == 0, r.r2 == 1 | 1 << 32 else { return false }                           // one word, a handle: the doorbell
    let doorbell = buffer.0
    guard sys(doorbellCall, doorbellRing, doorbell).status == 0 else { return false }
    let said = sys(Call.signalWait, s.r1, 1, UInt64(Clock.monotonic()) + 30_000_000_000)    // userboot has closed its copy
    return said.status == 0 && said.r1 == 1                                                  // its handles here close as the domain ends
}

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    log("athanor: hello: running in a spawned domain\n")
    guard var started = try? Startup.run(at: bootstrap), started.args.count == 1, Array(started.args[0].utf8) == [112, 114, 111, 103, 114, 97, 109] else {      // "program"
        _ = sys(Call.threadExit, 1); while true {}
    }
    if let endpoint = started.take(HandleType.user0), !handOver(endpoint.raw) { exit(Process.own, 8) }
    exit(Process.own, 7)
}
