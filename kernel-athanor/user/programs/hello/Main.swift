// [BM] hello: a program started by userboot in a domain of its own. Its argument is its bootstrap endpoint. It logs, calls the endpoint
// with one word, receives a handle to its own domain in the reply, and ends the domain with 7.

import Sys
nonisolated(unsafe) var buffer: (UInt64, UInt64, UInt64, UInt64) = (0xfeed, 0, 0, 0)

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    log("athanor: hello: running in a spawned domain\n")
    let r = sys(Call.ipcCall, bootstrap, address(of: &buffer), 1, 0x77, 3)
    if r.status != 0 || r.r1 != 0x78 || r.r2 != 3 { _ = sys(Call.threadExit, 1); while true {} }
    exit(buffer.0, 7)
}
