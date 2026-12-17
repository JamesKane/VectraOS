// [BM] hello: a program started by userboot in a domain of its own. Its argument is its startup block. It logs, reads the block
// (which holds a handle to its own domain), and ends the domain with 7.

import Sys
nonisolated(unsafe) var buffer: (UInt64, UInt64, UInt64, UInt64) = (0xfeed, 0, 0, 0)

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    log("athanor: hello: running in a spawned domain\n")
    guard let started = try? Startup.run(at: bootstrap), started.args.count == 1, Array(started.args[0].utf8) == [112, 114, 111, 103, 114, 97, 109] else {      // "program"
        _ = sys(Call.threadExit, 1); while true {}
    }
    exit(Process.own, 7)
}
