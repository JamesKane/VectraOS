// [BM] nodecat: a Node client for the status server. It makes the session Memory, attaches (the Memory travels in the call, a badge comes
// back in the reply), echoes a message inline, reads the status text through the session Memory and checks the bytes, and sends an
// out-of-range request that must be refused. It exits 0 when all of that holds.

import Sys

nonisolated(unsafe) var out: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0)

@_cdecl("user_main")
public func userMain(_ bootstrap: UInt64, _ unused: UInt64) {
    guard let s = startup(bootstrap) else { _ = sys(Call.threadExit, 1); while true {} }
    let service = s.extra
    let buf = address(of: &out)
    let mem = sys(Call.memCreate, 16, 0)
    if mem.status != 0 { exit(s.own, 10) }
    let map = sys(Call.vmMap, s.own, mem.r1, 0, 16 * 4096, 0, Prot.read | Prot.write)
    if map.status != 0 { exit(s.own, 11) }
    // attach: version 1, 64 KiB, the Memory handle as the last word
    out.0 = 1; out.1 = 16 * 4096; out.2 = mem.r1
    let at = sys(Call.ipcCall, service, buf, 3 | 1 << 8, Node.attach, 1)
    if at.status != 0 { exit(s.own, 20) }
    if at.r1 != 0 || at.r2 != 1 || at.r2 >> 32 != 0 { }                                  // (r1 is the tag, r2 the words and the handle count)
    if at.r1 != 0 { exit(s.own, 21) }
    if at.r2 >> 32 != 1 { exit(s.own, 22) }
    let session = out.0
    // inline echo
    out.0 = 0x1111; out.1 = 0x2222; out.2 = 0x3333
    let echo = sys(Call.ipcCall, session, buf, 3, Node.inline, 3)
    if echo.status != 0 || echo.r1 != 0 { exit(s.own, 30) }
    if out.0 != 0x1111 || out.1 != 0x2222 || out.2 != 0x3333 { exit(s.own, 31) }
    // a read through the session Memory: the request "status" at 0, a reply region at 4096
    store8(map.r1, 0x73); store8(map.r1 + 1, 0x74)
    out.0 = 0 | 2 << 32; out.1 = 4096 | 4096 << 32
    let read = sys(Call.ipcCall, session, buf, 2, Node.call, 1)
    if read.status != 0 || read.r1 != 0 { exit(s.own, 40) }
    if out.0 != 1000 { exit(s.own, 41) }
    var i: UInt64 = 0
    while i < 1000 { if load8(map.r1 + 4096 + i) != 0x61 + i % 26 { exit(s.own, 42) }; i += 1 }
    // a region past the end of the Memory
    out.0 = 0 | 2 << 32; out.1 = 65000 | 4096 << 32
    let bad = sys(Call.ipcCall, session, buf, 2, Node.call, 1)
    if bad.status != 0 || bad.r1 != 6 { exit(s.own, 50) }
    log("athanor: nodecat: attach, inline echo, a 1000-byte read through the session memory, and a refused range\n")
    exit(s.own, 0)
}
